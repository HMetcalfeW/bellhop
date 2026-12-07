# Bellhop: phone approvals and pairing, the UX pass (relay WP-R7)

Design and build plan for the last relay package. It replaces the WP-R7 sketch in
`docs/plans/bellhop-phone-relay.md` (the "relay plan") and fills in section 8.8 of
`docs/plans/bellhop-apple-settings.md` (the "settings plan"). Where this plan and the relay plan's
WP-R7 differ, this plan wins. The protocol, the threat model and every R6 decision in the relay
plan stand unless a row in section 6 says otherwise.

Line references are to `main` at `a9db846`. The playbook binds every builder; `AGENTS.md` wins
where they differ (agents commit with `--signoff` and open draft PRs in this repo).

## 0. Summary

- The owner found the phone and Mac hand-off unclear. Walking it as a new user finds 18 places to
  stall (section 3). The five worst: the island closes and silently cancels pairing while you are
  holding the phone; both devices ask the same question with no order; ntfy is first mentioned
  after pairing and the test alert is sent before the phone can receive it; every failure is one
  red sentence; and nothing can turn approvals on at all.
- Pairing becomes three counted steps with one job each: **Scan, Compare, Get alerts**. Each
  screen says what happens on which device. The phone confirms first, the Mac last. The test alert
  is sent when the user asks for it, after subscribing.
- The Phone page becomes a System Settings page: a master switch, away, three moment switches, a
  row that opens **Approve from Phone**, and test, subscription and unpair.
- Approvals are their own page, off by default, one switch per agent. Turning the switch on first
  sends a practice request that must be approved on the phone, so a switch that is on has been
  seen to work (H3).
- **No wire or key change.** The commitment, hello, reveal, six-digit number, signed reply and the
  Keychain record are untouched. Three decisions were open (section 6): H1 carried from the relay
  plan, H2 and H3 new; all three are now decided.
- Five work packages. Three can run in parallel; the two UI packages follow and sequence after
  PRs #42 to #45 (section 7).

## 1. Goal

A new user gets from "Phone: Off" to a phone that has shown a Bellhop alert without reading the
README, always knowing which device to touch next, and can then turn on approvals knowing exactly
what a phone may and may not approve.

## 2. Non-goals

- The protocol: keys, topics, commitment and reveal, the six-digit number, reply signatures,
  acknowledgements, the content policy, redaction, rate limits (relay plan 3.3 to 3.5, 3.8).
- `ApprovalPolicy`, `ReplyVerifier`, `DecisionServer`, `Await.swift`, the installers' logic.
- The alert wording. Relay decisions D6 and D7 stand: an approval alert reads `<Agent> needs you`.
- A separate design for the Codex approval row. Spike S5 passed (relay 3.10), so A1 shows the row beside Claude's in the same shape; only Codex's own constraints differ (see Decisions recorded).
- A network category switch. `net` stays off with no control.
- "Session name on lock screen". The service has the setter
  (`PhoneNotifications.swift:234`); it gets no row here. A separate decision.
- A custom server, token or page URL in the UI (`PhonePairing.Options` keeps its defaults).
- The phone's name or a paired date on the Mac: the hello carries neither, and adding one changes
  a sealed message.
- The Remote page's palette, the right-click menu, the session list, Sounds, Hooks, General, About.
- A native phone app, Web Push, ntfy action buttons (relay 1.4, 3.2).

## 3. The current flow, walked as a new user

Install, turn on phone alerts, pair, get an alert, approve. "Stall" is where a user can stop or
go wrong.

| # | Moment | What they see | Where | Stall |
|---|---|---|---|---|
| W1 | Settings root | `Phone   Set up ›` | `PhoneSettingsModel.swift:86-90`, `SystemSettings.swift:228` | An instruction in a column of states (`Sounds  On`). Minor. |
| W2 | Phone page | One row, "Set up phone alerts ›", and one footer line | `PhoneSettingsView.swift:12-13` | Nothing says a second app (ntfy) is needed, that two devices are involved, or that approvals exist. Only the README says to install ntfy first (`README.md:167`). |
| W3 | Click | A spinner, "Preparing pairing…", with "Set up by hand" and "Cancel" | `PhonePairingView.swift:12-13`, `:33-40`; the Mac is subscribing and publishing its commitment, `PhonePairing.swift:109-110`, `:213-221` | Offline, this becomes "Pairing was interrupted. Start again or set up by hand." (`PhonePairing.swift:27`, `:128`, `:133`). Nothing was interrupted, and the network is not named. |
| W4 | QR | "Scan with your phone’s camera" / "Opens the Bellhop pairing page." and two equal buttons | `PhonePairingView.swift:42-64` | No step count, nothing about what follows, no lifetime. "Set up by hand" is unexplained and quietly gives up approvals (`PhonePairing.swift:137-149`, `RelayProtocol.swift:21`, `:65`). |
| W5 | Pick up the phone | The pointer drifts off the island, or a click lands elsewhere. The island closes | Pairing is not a hold: `SettingsModel.swift:242`, `SettingsServices.swift:54-57`, `IslandController.swift:1193-1197`. Closing discards the attempt: `SettingsModel.swift:486-495`, `:573` | **The worst one.** The phone then says "Your Mac did not answer. Keep Bellhop's pairing sheet open." (`relay.mjs:709`). There is no sheet, and nothing on the Mac said to keep anything open. Start over with a new QR. |
| W6 | Two minutes pass | Red text: "Pairing expired. Start again to get a new code." | Lifetime `PhonePairing.swift:64`, `:176-184`; it covers scan through Confirm. Message `:28`; view `PhonePairingView.swift:156-166` | No warning. "Code" before any number was seen. The phone is left on its own error. |
| W7 | Phone opens the page | "Pairing", then "Your Mac should show this same number. Nothing is saved until you say they match." above `......` | `index.html:41-43`, `relay.mjs:657`, statuses `:706`, `:715`, `:718` | It talks about a number that is not there yet. |
| W8 | Same moment, Mac | The QR vanishes and the spinner says "Preparing pairing…" again | `PhonePairing.swift:235`, `PhonePairingView.swift:12-13` | Looks like it restarted. The Mac knows the phone arrived and does not say so. |
| W9 | Number on both | Mac: "Does your phone show this code?" Confirm, Set up by hand, Cancel. Phone: "Does your Mac show the same number?" They match, They differ | `PhonePairingView.swift:66-85`; `relay.mjs:722-724`, `index.html:46-49` | Each device asks about the other and neither says who goes first. "Code" on one, "number" on the other. "Set up by hand" sits between Confirm and Cancel and throws the pairing away for an alerts-only one (`SettingsModel.swift:710`). |
| W10 | Mac Confirm first | The Mac saves and leaves for the Phone page | `PhonePairing.swift:156-165`, `SettingsModel.swift:712-716`; the phone sends nothing after "They match", `relay.mjs:730-742` | If "They match" is never tapped the Mac holds a key no phone has. Alerts may work; approvals never will; nothing can tell. |
| W11 | Phone, after "They match" | "Paired. Press Confirm on your Mac too." then a five-item "Get alerts" list | `relay.mjs:738-741`, `index.html:51-69` | First mention of installing ntfy. iPhone has no one-tap subscribe (the link is Android's, `index.html:55`, `relay.mjs:585-587`). Leaving for the App Store can reload the page; the secret is gone from the address (`relay.mjs:664`) and list mode shows no topic (`:754-783`). The fallback is retyping a 34-character topic from the Mac (`PhonePairingView.swift:113-134`; its QR is Android only, `:99`). |
| W12 | Mac, same moment | "Test sent to ntfy. If it doesn’t arrive, check the topic and ntfy’s notification permissions." | Sent on Confirm: `SettingsModel.swift:715`, `:742-746`; text `PhoneSettingsModel.swift:125-129` | The test goes out before the phone can have subscribed. Nothing arrives, and the page says it was sent. |
| W13 | Paired page | "Pause phone alerts", "Only when I’m away", loose −/+ buttons, "Claude All 3 ›", "Codex All 3 ›", three actions | `PhoneSettingsView.swift:53-111` | A switch that is on when things are off (`:55`). Controls outside any group (`:67-81`). Six switches behind two pages (`:83-91`, `:152-172`). Nothing shows what is paired or that approvals exist. Errors are red sentences (`:246-257`), against "hue only on state dots". |
| W14 | First real alert | Nothing, if they are at the desk | "Only when I’m away" defaults on: `RelayProtocol.swift:27-28`, `PhoneNotifications.swift:423-427` | Correct, but a user testing at the Mac concludes it is broken. |
| W15 | Approve | There is no control | `setApprovalEnabled` (`PhoneNotifications.swift:240`) has no caller in `Sources`; the hook entry exists only as a command (`BellhopHook/main.swift:35-36`) | The feature cannot be turned on. This is the item's goal. |
| W16 | Approval alert opens another browser | "This phone isn't paired. Pair again from Bellhop on your Mac." | `index.html:34-37`, `relay.mjs:644`; relay fact N10 is unverified | Untrue, and it sends the user round the pairing loop again. |
| W17 | Switch on, session already open | Nothing | Hooks load when a session starts (relay 9, step 3) | Approvals do not work for sessions that were open, and nothing says so. |
| W18 | Disconnect | "Stop sending alerts to this phone?" | `PhoneSettingsView.swift:113-123`; the await entries stay (relay 5.1.2 item 5) | Does not say the phone keeps its ntfy subscription and its page record (only `README.md:191-193` does). |

One thing outside the flow: `scripts/test.sh` and CI do not run the Remote page's tests
(`docs/remote/relay.test.mjs`). The page holds the signing key. WP-R7-2 fixes that.

## 4. The design

Mock-ups were rendered for every screen below; their names are in section 5. They are static
renders built from the kit's metrics, not the app. The builders' snapshots replace them.

### 4.1 Words

| Thing | Word | Why |
|---|---|---|
| The action | **Pair**, **Unpair** | The README, the phone page and the relay plan say "pair". The Mac said "set up" and "disconnect". One verb. |
| The QR | **code** | "Scan this code." |
| The six digits | **number** | The phone page already says "number". "Code" for both made "get a new code" ambiguous (W6). |
| The stop switch | **Phone Alerts** (on or off) | A switch is on when the thing is on (W13). |
| The feature | **Approve from Phone** | The relay plan's name for the switch. |

### 4.2 Pairing: three steps

Header title "Pair Phone". The crumb position beside the camera (settings plan section 7) reads
`Step 1 of 3`. Every screen has the same shape: an object at the left, words at the right, actions
in the foot with the default at the trailing edge (settings plan S18). Page height stays 256.

| Step | The Mac shows | The phone shows | Who acts |
|---|---|---|---|
| 1 Scan | The QR on a white 144 pt tile. "Scan with your phone’s camera" / "It opens Bellhop’s pairing page in your phone’s browser." Then the three steps as a short list, the current one in primary: Scan this code, Compare a 6-digit number, Get alerts in the ntfy app. "This code works for 2 minutes. Keep it off shared screens." Foot: "Set Up by Hand…", "Cancel". | Camera, then "Pairing with your Mac" with a spinner and "Keep Bellhop open on your Mac." | Phone |
| 2 Compare, arriving | The tile becomes a spinner: "Phone connected" / "Getting the number to compare…". Step 2 is current. | The same spinner | Nobody, for a second or two |
| 2 Compare | The number, 34 pt mono, on a raised tile. "Does your phone show this number?" A phone glyph: "**On your phone**, tap They Match." A Mac glyph: "**Then on this Mac**, click Confirm." "Different numbers? Click Cancel. Someone else may have scanned the code." Foot: "Cancel", "Confirm". | "Step 1 of 2", "Check this number", the number, "Your Mac shows a number too. Tap They Match only if every digit is the same. Nothing is saved until you do." They Match, They Differ. | Phone first, then Mac |
| 2 Compare, phone done | Unchanged | A bordered card at the top: "**Saved on this phone.** Now click **Confirm** on your Mac." Step 2 starts under it. | Mac |
| 3 Get alerts | "Paired. Now get alerts on your phone", then a group of three numbered rows: Install the free ntfy app; Subscribe to your Bellhop topic ("The Bellhop page on your phone has the button and the topic."); Then send a test alert from here. Foot: "Not Now", "Send Test Alert". | "Step 2 of 2", "Get alerts", the steps for this phone (4.4), "Done". | Phone, then Mac |
| 3 Sent | Under the group: "Sent. Look for “Bellhop test notification” on your phone." Foot: "Didn’t arrive?", "Send Again", "Done". | The alert on the lock screen | Mac: Done |

"Didn’t arrive?" swaps the line under the group for: "Check that ntfy shows your Bellhop topic,
that notifications are allowed for ntfy, and that a Focus isn’t hiding it. The topic is under
ntfy Subscription." "Done" and "Not Now" go to the Phone page.

Decisions, each `architect decided`:

| # | Decision | Why |
|---|---|---|
| P1 | **Pairing holds the island open.** While a pairing page is showing, the pointer leaving the island does not close it. A click outside, Esc, Back and the hot key still close it, and closing still discards an unconfirmed attempt. | W5. The user's hands and eyes are on the phone. It is the existing hold used for a text field and a drag (`SettingsHolds.any`), so the rule for "what still closes it" is already the tested one. The 120 s lifetime and the screen-share protection (`sharingType = .none`) are unchanged, so the QR is not exposed for longer than the relay plan allows. |
| P2 | **The Mac says when the phone arrives.** A new state between scan and compare, shown as "Phone connected". | W8. The Mac already knows: it has the hello. |
| P3 | **The phone confirms first, the Mac last, and both screens say so.** | W9, W10. If the order is broken the phone still shows They Match and still works. Phone-first also leaves the cheaper orphan: a phone record the Mac never saved is a dead row to forget; a Mac record the phone never saved is approvals that silently never work. |
| P4 | **No new message.** A signed "phone confirmed" notice, which would let the Mac show the phone's tap and hold Confirm until it arrives, was considered and not taken. | It adds a parsed message and a wait to security-reviewed pairing code. Under an attack the attacker could forge it, so the Mac's own click would stay the gate either way. P3 plus the practice request (H3) catch a half-finished pairing without it. |
| P5 | **"Set Up by Hand…" lives on step 1 and on the "can’t reach" failure only**, at the leading edge, away from the default. Its page says "Alerts only. Approving from your phone needs pairing with the QR code." and ends in the same step 3. | W4, W9. It is a different, lesser pairing and must not sit beside Confirm. |
| P6 | **Confirm leads to step 3, not to the Phone page, and nothing is sent until "Send Test Alert".** | W11, W12. The test proves something only after the phone has subscribed. |
| P7 | **A static "works for 2 minutes" line, no countdown.** | A ticking clock adds pressure for no gain, and a snapshot of it is never stable. Expiry is a calm, named state (4.3). |
| P8 | **Step 3 is not remembered.** If the island is closed during step 3 the pairing is already saved; the paired page's "Send Test Alert" and "ntfy Subscription" rows cover the rest. | No stored "set-up finished" flag to keep true. |
| P9 | **The click guard on Confirm stays** (`IslandController.swift:521-524`) and gains "Send Test Alert", "Done" and "Not Now" on step 3. | The page changes under a resting pointer at each step. |

### 4.3 Failures and retry

A failure keeps the page's shape: a glyph on the left tile, a state dot and a headline, one or two
sentences, and the way forward as the default button. No red text anywhere (settings plan S2: a
failed thing carries a red dot beside grey words; one that needs you, an amber dot).

| Case | Dot | Headline and text | Buttons |
|---|---|---|---|
| The code ran out (`expired`) | amber | "This code expired" / "Codes last 2 minutes. Get a new one and scan again." | Cancel, **New Code** |
| The relay cannot be reached before a code is shown | red | "Can’t reach ntfy.sh" (the server's host) / "Bellhop couldn’t reach the alert service. Check this Mac’s internet connection, then try again." | Set Up by Hand…, Cancel, **Try Again** |
| The connection dropped after the scan | red | "Pairing was interrupted" / "The connection dropped before the numbers were confirmed. Nothing was paired. Start again and scan the new code." | Cancel, **Start Again** |
| A second device answered (`multipleDevices`) | red | "More than one phone answered" / "Someone else may have scanned this code. Nothing was paired. Start again with a new code." | Cancel, **Start Again** |
| The Keychain refused the save | red | "Couldn’t save the pairing" / "Bellhop couldn’t write to your Keychain. Try again." (the number stays on screen, as today) | Cancel, **Try Again** |
| The test alert could not be published (step 3) | red | Under the group: "Couldn’t reach ntfy.sh. Check this Mac’s connection and send again." | Done, **Send Again** |

`PhonePairing.Failure.unavailable` splits in two, by whether the attempt had reached the scan
state: `unreachable` before, `interrupted` after. Nothing else about the state machine changes:
"no retry after the hello" stays, every retry is a new secret, nonce and QR.

On the phone, the matching messages name the Mac's button: "Your Mac did not answer. Keep
Bellhop’s Pair Phone screen open on your Mac." (Try Again); "Pairing interrupted. On your Mac,
click Start Again and scan the new code."; after They Differ, "Cancelled. Nothing was saved. On
your Mac, click Cancel."

### 4.4 The phone's page

Copy and structure only. No exported function that derives, seals, signs or verifies changes, and
the cross-implementation vectors must pass untouched.

- **While connecting:** "Pairing with your Mac", a spinner, "Keep Bellhop open on your Mac." The
  number's placeholder and the sentence about it appear only with the number (W7).
- **Number:** as the table in 4.2. Button labels "They Match", "They Differ".
- **After They Match:** the "Saved on this phone" card, then "Get alerts", with the steps for the
  phone in hand, chosen from the user agent:
  - iPhone and iPad: get the ntfy app (a link to its App Store page); "Copy Topic"; "In ntfy, tap
    +, paste the topic, tap Subscribe."; "On your Mac, click Send Test Alert."
  - Android: get the ntfy app (a link to its Google Play page); "Subscribe in ntfy" (the existing
    `ntfy://` link); "On your Mac, click Send Test Alert."
  - Anything else, or a server with a path: both lists under "iPhone" and "Android" headings.
  - A server other than the default adds "turn on Use another server" and "Copy Server" to the
    iPhone steps.
  The two store addresses are taken from `docs.ntfy.sh/subscribe/phone/` when the package is
  built; they are not guessed here.
- **Alert setup, later:** list mode gains an "Alert setup" row per paired Mac that shows the same
  steps again from the stored record (W11). The record already holds the topic names; nothing new
  is stored.
- **Not paired:** "This browser isn’t paired" / "If you paired in another browser on this phone,
  open this page there. Otherwise pair again from Bellhop on your Mac." (W16).
- **Practice request** (H3): the category label for `test` is "Practice. Nothing runs on your Mac."

`architect decided`: platform-specific steps, because showing an iPhone user an Android button
they cannot use is the first thing they try. `architect decided`: the store links are plain text
links, no logos (`AGENTS.md`).

### 4.5 The Phone page

Root row value: `Off` (not paired), `On`, `Paused` (Phone Alerts off), red dot `Can’t reach ntfy`
(the last alert failed), red dot `Can’t read pairing` (the Keychain record is unreadable).

**Not paired** (216): one row, "Pair Phone… ›". Footers: "Get an alert on your phone when Claude
or Codex needs you, finishes or hits an error. You’ll need your phone and the free ntfy app." and
"Approving requests from your phone is a separate switch. It stays off until you turn it on."

**Paired** (488):

| Group | Rows |
|---|---|
| 1 | **Phone Alerts**, 48 pt, with a status line under the name, and the switch. Status: `On · through ntfy.sh`; off: `Paused. Nothing is sent to your phone.`; red dot `Last alert couldn’t reach ntfy.sh`; a by-hand pairing adds `· alerts only`. **Only When I’m Away**, switch. **Away After**, the value `3 min` and a − + pair, inside the row. Footer: "Away means this Mac is locked, its display is asleep, or it has been idle this long." |
| 2, header "Alert me when an agent" | **Needs you**, **Finishes**, **Hits an error**: each with its moment dot and a switch. |
| 3 | **Approve from Phone**, value `Off` or the agents that are on (`Claude Code`), chevron. Footer: "Separate from alerts. Off until you turn it on."; once an agent is on, "Separate from alerts. Only while you’re away, and never automatically." For a by-hand pairing there is no row, only: "Approving from your phone needs pairing with the QR code. Unpair, then pair again by scanning." |
| 4 | **Send Test Alert** (`Sending…`, then a line under the group: "Sent. Look for “Bellhop test notification” on your phone."); **ntfy Subscription ›** (today's page, retitled); **Unpair…** |

While Phone Alerts is off, "Send Test Alert" is dimmed and not a target, as today. The other rows
stay editable, so the page can be set up before alerts are switched back on.

**Unpair** opens the kit's confirm line in the row: "Unpair this phone?" / "Alerts and approvals
stop. Pair again to restart them." Cancel, Unpair. Afterwards the not-paired page shows one grey
line until the page is left: "Unpaired. On your phone, delete the Bellhop topic in ntfy and tap
Forget This Mac on the Bellhop page." (W18). Unpair also removes both agents' await hook entries.

The Keychain-unreadable and pending-stop states keep today's behaviour and actions, restyled as a
red dot with grey words.

Decisions, each `architect decided`:

| # | Decision | Why |
|---|---|---|
| G1 | **"Phone Alerts" replaces "Pause phone alerts".** Same stored `paused`, shown inverted. It stops approvals too, as pause does today. | W13. The first row of a System Settings pane is its master switch. |
| G2 | **Moments are three switches on the page, for both agents at once.** A switch is on when either agent has that moment on; a click sets both. The per-agent pages and their route go. | The settings plan 8.8 and the queue item both specify per moment. The question a user has is "which moments reach my phone"; per-agent taste already has a home in Sounds. It removes two pages. A record saved under the per-agent pages still loads and keeps alerting as saved until a switch is touched. |
| G3 | **Away After is a row with its stepper inside the group**, always shown while paired. | W13. It keeps the two existing actions and adds no route. It is always shown because approvals use the same threshold whatever "Only When I’m Away" says. |
| G4 | **Approvals are a row that opens a page, not switches on this page.** | The brief: separate from alerts. The explanation of what a phone may approve needs room, and the root of the Phone page stays a list of alerts. |
| G5 | **Errors are a dot and grey words.** `PhoneStatusLine` stops tinting text. | `AGENTS.md`: hue only on state dots, provider icons and root tiles. |
| G6 | **Heights:** not paired 216, pairing 256, paired 488, Approve from Phone 384, ntfy Subscription 256 as today. | The paired page needs the full height. The child pages are shorter than their parent; the settings plan's hold after a shrink (S6) already covers that, as it does for today's sub-pages. |

### 4.6 Approve from Phone

The page (384):

| Group | Rows |
|---|---|
| 1 | **Claude Code**: the provider's icon (fallback tile in snapshots), a status line, the switch. Only the switch is a target, as on Hooks (settings plan S9): a stray click must not edit `~/.claude/settings.json`. Footer when off: "While this is off, requests are answered at the Mac." When on: "Applies to Claude sessions started from now on. Restart the ones already open." (W17). |
| 2, header "Allow from phone" | **File edits in the project**, **File reads and searches in the project**: switches, both on by default. Footer: "Never from your phone: shell commands, MCP tools, web requests, files outside the project, and protected files such as .env and .git. Those wait for you at the Mac." |
| 3 | **Show Activity Log**, with an out-arrow: reveals `relay-audit.jsonl` in Finder. Footer: "A request reaches your phone only while you’re away, and shows the whole change before you can approve. Unanswered requests stay at the terminal. Nothing is ever approved automatically." |

Turning the switch on (with H3):

1. A click on the off switch opens the confirm line under the row; the switch stays off.
   "Turn on approvals for Claude Code?" / "First, approve a practice request on your phone."
   Cancel, **Send Request**.
2. Status "Waiting for your phone…", the switch dimmed, the line: "Approve the practice request on
   your phone" / "Open the Bellhop alert and tap Approve. Nothing runs on this Mac." Cancel.
3. A verified approve: save the switch, then run `bellhop-hook approve-install claude`. If the
   command fails the switch goes back off, with a red dot and "Couldn’t update settings.json".
4. No answer in 120 s, a deny, or any error: the switch stays off. Red dot "No answer from your
   phone" (or "You denied the practice request"), the line: "The practice request wasn’t approved"
   / "Open Bellhop Remote in the browser you paired with." Cancel, **Try Again**.

Turning it off does not ask: save the switch first (the socket stops at once), then
`approve-uninstall claude`.

While Phone Alerts is off the switch is dimmed with the status "Paused".

Decisions:

| # | Decision | Marked |
|---|---|---|
| A1 | One page, one switch per agent that can approve. The Codex row is shown now that S5 has passed (H1); a dimmed "coming soon" row is not shipped (settings plan S11). | architect decided |
| A2 | The two category switches are shown. This overrides relay D14 ("R7 adds no category switches"). | architect decided: the brief and the queue item both ask for the categories; the stored keys exist, so there is no migration |
| A3 | The never-list and the "never automatically" line are always on the page, not behind a link. | architect decided: the safety rule is the product's promise and belongs beside the switch |
| A4 | Off does not ask; on does. The reverse of Hooks. | architect decided: on grants a phone authority over the Mac, off only removes it |
| A5 | The log opens in Finder, not in the island. | architect decided: a log viewer is a new page for a file the user rarely needs; About's GitHub row sets the precedent for leaving the island |
| A6 | The practice request runs every time approvals go from fully off to on. Nothing records that it once passed. | architect decided: a stored "tested" flag would outlive a cleared browser or a changed default browser, which are exactly what the practice run catches |

## 5. Mock-ups

Static renders at 2x of the screens above, made in the session scratchpad from the kit's metrics
and `Theme` values. They are not committed; the lead records their location in the queue item.

| File | Shows |
|---|---|
| `01-pair-scan` to `06-pair-test-sent` | The six pairing moments, the Mac beside the phone |
| `07-pair-failures` | Expired, can't reach, interrupted, more than one phone |
| `08-pair-by-hand` | Set up by hand |
| `09-root-phone-row` | The root row's four values |
| `10-phone-off`, `11-phone-paired`, `12-phone-paused`, `13-phone-error`, `14-phone-approvals-on` | The Phone page states |
| `15-phone-unpair-confirm`, `16-phone-unpaired-note`, `17-phone-paired-by-hand` | Unpair, and a by-hand pairing |
| `18-approve-off`, `19-approve-ask`, `20-approve-practice`, `21-approve-on`, `22-approve-practice-failed` | Approve from Phone, the practice request beside the phone |
| `23-approve-on-the-phone` | The alert, the request, the confirmation, and the wrong-browser message |

## 6. Open decisions

Everything in section 4 is `architect decided` where marked. These three are not.

| # | Decision | Marked |
|---|---|---|
| H1 | Carried from the relay plan (5.1.4). Spikes S2 (Claude honours an allow while its own prompt is showing) and S5 (Codex honours allow and deny). | **decided 2026-12-07**: both passed (results in the relay plan, WP-R0). Both switches are offered; see Decisions recorded |
| H2 | Give the Compare step its own two minutes: restart the 120 s limit when the number appears. Today one limit covers scan through Confirm (W6), so a scan at 1:50 leaves ten seconds to compare on two devices, and a failure there costs a restart on both. After the reveal the number is fixed, so extra time gives a guesser nothing; but it changes a stated property ("the sheet closes itself after 120 s") and keeps the secret in memory for up to four minutes. | **needs Hunter**. Recommended: yes. Without it, WP-R7-1 leaves the limit alone |
| H3 | The practice request (4.6). It adds one entry point to `ApprovalCoordinator` and lets the Mac listen for a signed reply while approval is still off, for up to 120 s, only after the user asks. It never reaches `decide.sock` or a hook, and uses the same verifier. Without it the switch turns on directly and the first sign that approvals do not work on this phone (W10, W16) is an agent found stuck at its prompt. | **needs Hunter**. Recommended: yes. It touches reviewed security code, so it is not the architect's to wave through. Without it, drop the practice items from WP-R7-2, -3 and -5; the switch then asks "Turn on approvals for Claude Code?" with Cancel and Turn On |

## 7. Work packages

Builders are Sonnet, each in its own worktree from a fresh `origin/main`. Every package ends with
`swift build -c release` at zero warnings as well as its own command. One session runs the full
`scripts/test.sh`; builders run the focused commands below.

**Order and overlap with open PRs.** R7-1 and R7-2 own files that no open PR touches and can
start now. So can R7-3 without H3. With H3 it edits
`Tests/BellhopTests/ApprovalCoordinatorTests.swift`, which #39 and #43 also edit, and
starts after #39 and #43 merge. R7-4 and R7-5 edit
`IslandController.swift` (#42, #43, #44, #45), `SettingsModel.swift` and `SystemSettings.swift`
(#43, #44, #45), `SettingsMenuView.swift` (#43, #44, #45), `SettingsTypes.swift` and
`SettingsView.swift` (#43), `Snapshot.swift` (#42, #43, #45), `App.swift` (#43, #45),
`SettingsMenuViewTests.swift` (#43, #44, #45), `SettingsClickGuardTests.swift` and
`SettingsServicesTests.swift` (#43) and `README.md` (#43): they start only after #42 to #45 have
merged, and #42 changes the island's geometry, so their snapshots must be rendered on top of it.

```
R7-1 ─┐
R7-3 ─┼─> R7-4 ──> R7-5
R7-2 ─────────────┘   (R7-5 needs R7-2's practice label only with H3)
```

### WP-R7-1: pairing states

- **Owns:** `Sources/Bellhop/PhonePairing.swift`, `Tests/BellhopTests/PhonePairingTests.swift`.
- **Depends on:** nothing.
- **Spec.**
  - `State` gains `connected`, set where the first valid hello is accepted (today `.preparing`,
    `:235`) and held until the reveal is published.
  - `Failure.unavailable` becomes `unreachable` and `interrupted`. An attempt that fails before it
    has reached `.scan` is `unreachable`; after, `interrupted`. `expired` and `multipleDevices`
    are unchanged.
  - `ManualSetup`, `confirm()`, the handshake, the stream cap, the nonce and secret handling: not
    edited. No change to any byte published or accepted.
  - With H2 only: the deadline restarts when the reveal has been published.
- **Tests.** `connected` appears after a hello and before `compare`; a stream that never opens, a
  failed commit publish and a transport that cannot be built each give `unreachable`; a stream
  that ends after scan, a failed reveal publish and a reply flood each give `interrupted`; a
  second different hello still gives `multipleDevices`; expiry still gives `expired` at 120 s
  (and, with H2, at 120 s after the number, not before). No wall-clock waits: the injected clock
  and sleep.
- **Acceptance:** `scripts/test.sh unit --filter PhonePairing`.

### WP-R7-2: the phone's page

- **Owns:** `docs/remote/index.html`, `docs/remote/relay.mjs`, `docs/remote/relay.css`,
  `docs/remote/relay.test.mjs`, `scripts/test.sh`.
- **Depends on:** nothing.
- **Spec.** Section 4.4, and the phone column of 4.2 and 4.3.
  - The connecting, number, saved and steps states; the platform choice as one exported pure
    function of a user-agent string and the server URL; "Alert setup" in list mode; the
    not-paired text; with H3, `test` in `CATEGORY_LABELS`.
  - The functions that parse the fragment, derive keys, seal the hello, check the commitment and
    reveal, compute the number, sign a reply and verify an acknowledgement are not edited.
    `textContent` only; the CSP line is unchanged.
  - `scripts/test.sh` runs `node --test docs/remote/` as one of its steps and fails, naming the
    install command, when `node` is missing. `architect decided`: the page holds the signing key
    and its tests are in no gate today.
- **Tests.** Existing vectors pass with no edit to their expectations. New: the platform function
  for an iPhone, an iPad, an Android phone, a desktop browser and an empty string; a server with a
  path gives both lists and no `ntfy://` link; a non-default server adds the server step; "Alert
  setup" renders the topic from a stored record and nothing from an empty store; the `test` label
  is accepted and an unknown category is still refused.
- **Acceptance:** `node --test docs/remote/` and `scripts/test.sh` green.

### WP-R7-3: services for the page

- **Owns:** `Sources/Bellhop/PhoneNotifications.swift`, `Tests/BellhopTests/PhoneNotificationsTests.swift`,
  new `Sources/Bellhop/PhoneApprovalHooks.swift`, new `Tests/BellhopTests/PhoneApprovalHooksTests.swift`.
  With H3 also: `Sources/Bellhop/ApprovalCoordinator.swift`,
  `Tests/BellhopTests/ApprovalCoordinatorTests.swift`, `Sources/Bellhop/RelayProtocol.swift`,
  `Tests/BellhopTests/RelayProtocolTests.swift`.
- **Depends on:** nothing without H3. With H3: #39 and #43 merged (they edit the coordinator's tests).
- **Spec.**
  - `PhoneNotifications`: `setAlertEnabled(_:moment:)` writes both agents in one save;
    `Preferences.alertEnabled(moment:)` is true when either agent has it on.
    `setCategoryEnabled(_:category:)` accepts `edit` and `read` only and throws for anything else;
    `Preferences.categoryEnabled(_:)`. Existing members are not changed.
  - `PhoneApprovalHooks`: one function that runs `bellhop-hook approve-install|approve-uninstall
    <agent>` through `Run.detached` and hands back the exit code and output, behind a protocol so
    the model's tests use a fake. `Hooks.run` is not edited.
  - With H3, `ApprovalCoordinator.practice(finish:) -> () -> Void`. It needs `approvalLink`
    (a QR pairing, not paused) and refuses when a practice request is already waiting or a flood
    block is in force. It skips the policy, the away rule and the per-session and hourly counts,
    because there is no tool call to judge. It seals a `RequestDetail` with agent `Bellhop`, title
    `Practice request`, tool `Practice`, category `test`, session id `practice`, a fixed text and
    a 120 s expiry, registers it in the same pending table and reply stream, and publishes the
    detail and then the alert. `finish` gets `.allow` or `.deny` only for a verified reply to that
    request id, and `nil` for every other end. Its waiter is created here and is never one the
    `DecisionServer` handed over, so nothing it does can write to a socket. The alert is a new
    `AlertMessage.Kind.practice` reading `Practice request`, with the request link, sent through a
    new `PhoneNotifications.sendPracticeAlert(requestID:)` that counts against the test-alert
    budget.
  - Coordinator end conditions from spikes S2 and S5 (relay WP-R7, requirements 3 and 4); they
    apply because H3 is decided, so this package owns the coordinator. A new entry
    `sessionMoved(agent:sessionID:event:)` ends a waiting request for that session, with no
    decision and audit `local_answer`, on the matching `PostToolUse`, the denial, `Stop`,
    `UserPromptSubmit` or `SessionEnd`; and the coordinator watches presence so that a flip from
    away to present ends every waiting Codex request and no Claude request. The practice request
    is not ended by either. `App.swift` (R7-5) feeds the entry from the store's events.
- **Tests.** Positive and negative for each member. For the end conditions: each listed event
  ends a waiting request unanswered; an event for another session or tool ends nothing; the
  presence flip ends Codex requests only, and present to away ends nothing; a reply after the end
  gets no decision and one `late` acknowledgement. For the practice path: allow and deny reach
  `finish`; expiry, a bad signature, a reply for another id, pause, unpair, a stream that never
  opens and a failed publish each give `nil`; a practice request while one is waiting is refused;
  a by-hand pairing is refused; **a practice reply never calls a hook waiter's `finish`, and a
  hook waiter's reply never calls the practice `finish`** (both in the table at once); it works
  with approval off for every agent and leaves `setListening` untouched.
- **Acceptance:** `scripts/test.sh unit --filter 'PhoneNotifications|PhoneApprovalHooks|ApprovalCoordinator|RelayProtocol'`.

### WP-R7-4: the pairing flow and the Phone page

- **Owns:** `Sources/Bellhop/PhonePairingView.swift`, `Sources/Bellhop/PhoneSettingsView.swift`,
  `Sources/Bellhop/PhoneSettingsModel.swift`, `Sources/Bellhop/SettingsTypes.swift`,
  `Sources/Bellhop/SettingsModel.swift`, `Sources/Bellhop/SettingsView.swift`,
  `Sources/Bellhop/SettingsMenuView.swift`, `Sources/Bellhop/SystemSettings.swift`,
  `Sources/Bellhop/IslandController.swift`, `Sources/Bellhop/Snapshot.swift`,
  `Sources/Bellhop/SettingsServices.swift`, `Tests/BellhopTests/SettingsServicesTests.swift`,
  `Tests/BellhopTests/PhoneSettingsModelTests.swift`, `Tests/BellhopTests/SettingsClickGuardTests.swift`,
  `Tests/BellhopTests/SettingsMenuViewTests.swift`, `Tests/BellhopTests/SystemSettingsTests.swift`,
  `docs/screens/settings-phone-*.png`, `docs/screens/settings-root-phone-*.png`.
- **Depends on:** R7-1, R7-3; #42 to #45 merged.
- **Spec.** Sections 4.1 to 4.3 and 4.5, Mac side.
  - The pairing page: the three steps, the crumb, the failure states, by hand. A model value for
    the step (`scan`, `connected`, `compare`, `finish`) so that Confirm moves to `finish` and does
    not send a test; "Send Test Alert", "Done" and "Not Now".
  - The hold (P1): `SettingsHolds` gains `pairingPhone`, part of `any`, read from the model while a
    pairing page is showing; `SettingsModel.holdsOpen` includes it. `outsideClickCloses` is unchanged.
  - The Phone page as 4.5. `PhoneSettingsAction`: `toggleMoment` takes a moment only; `moments`
    and the `phoneAlerts` route go, with their snapshot. `SettingsLayout`: paired is `full`.
  - The Approve from Phone row is not built here; group 3 is R7-5's.
  - The root row's value and dot (`SystemRows.rootRows` gains the dot for Phone).
  - `PhoneStatusLine` draws a dot and grey words.
  - Unpair calls the hook runner for both agents after the record is gone, and shows the note.
  - Snapshots: one per row of the tables in 4.2, 4.3 and 4.5, including by hand, paused, error,
    unpair and the note. Stale shots are deleted.
- **Tests.** Model: Confirm leaves the route on pairing at `finish` and queues no test; a test is
  sent only by the action; Done and Not Now reach the Phone page; a failed save keeps the number;
  each failure maps to its headline; a moment switch reads "either" and writes both; the master
  switch writes `paused` inverted; with the master off the test row is not a key row; unpair calls the
  runner twice and survives its failure. Holds: with a pairing page showing, a pointer outside
  does not start the leave timer and an outside click still closes and discards. Click guard: the
  step-3 buttons. Root: each value and dot.
- **Acceptance:** `scripts/test.sh unit --filter 'PhoneSettings|SettingsClickGuard|SettingsMenuView|SystemSettings|SettingsServices'`;
  then the `bellhop-snapshots` skill: render with `Bellhop --snapshot <dir>`, open every new and
  changed Phone shot, and say what each shows.

### WP-R7-5: Approve from Phone, hook entries, README

- **Owns:** new `Sources/Bellhop/PhoneApprovalView.swift`, new
  `Tests/BellhopTests/PhoneApprovalModelTests.swift`, `Sources/Bellhop/App.swift`, `README.md`,
  `docs/TODO.md`, `docs/screens/settings-phone-approve-*.png`; and, after R7-4 has merged, further
  edits to `PhoneSettingsModel.swift`, `PhoneSettingsView.swift` (group 3), `SettingsTypes.swift`,
  `SettingsModel.swift`, `SettingsView.swift`, `IslandController.swift`, `Snapshot.swift`.
- **Depends on:** R7-4 merged (same files, so it is a sequence, never a parallel build); R7-3;
  R7-2 for the practice label; R7-3 with the coordinator's end conditions (H1 is decided).
- **Spec.** Section 4.6, the Approve row of 4.5, and relay plan WP-R7's hook rules.
  - Route `phoneApproval` (384). Actions for the switch, its confirm line, the two categories and
    the log. The switch alone is a target.
  - On: confirm, practice (H3), save, `approve-install`; a failed install saves the switch off
    again. Off: save, then `approve-uninstall`. `App.swift` hands the coordinator's `practice`
    and the hook runner to the controller.
  - No `UserDefaults` anywhere in the phone files (relay plan's acceptance, kept).
  - README: "Phone alerts" rewritten to the three steps; a new "Approve from your phone" section
    with what can and cannot be approved, the practice request, "restart open sessions", and the
    residual risks of relay plan section 10. `docs/TODO.md`: the on-device checks of 8.3.
  - Snapshots: off, asking, waiting, on, failed, paused, and the Phone page with the row `Off` and
    `Claude Code`.
- **Tests.** Off after pairing; no row for a by-hand pairing; the switch is on only after a
  verified practice allow and a zero exit from the installer; a deny, a `nil`, a Cancel and a
  non-zero exit each leave it off and written off; off writes before it uninstalls; the category
  switches write `edit` and `read` and nothing else; with Phone Alerts off the switch is not a
  target; the click guard covers the confirm line.
- **Acceptance:** `scripts/test.sh unit --filter 'PhoneApproval|PhoneSettings|SettingsClickGuard'`;
  the snapshots rendered and looked at;
  `rg -n "UserDefaults" Sources/Bellhop/Relay*.swift Sources/Bellhop/Phone*.swift Sources/Bellhop/Approval*.swift Sources/Bellhop/DecisionServer.swift`
  prints nothing.

### After the last package

The full `scripts/test.sh` twice (R7-3 and R7-4 touch timing), and one Opus reviewer with the
diff, this plan and the playbook. Security brief: try to get an allow to a hook waiter through the
practice path, or a practice result from a hook's reply; try to finish pairing with the Mac's
Confirm skipped; try to keep a QR on screen past its limit through the hold; try to make the page
show or store anything it did not before; try to turn the switch on without a verified practice
reply or with a failed install.

## 8. Test plan

### 8.1 By output path

| Path | Positive | Negative |
|---|---|---|
| Pairing by QR (Mac) | scan, connected, compare, finish in order; Confirm saves once | each failure of 4.3; Confirm outside compare does nothing; a closed island discards before Confirm and keeps the record after |
| Pairing by hand (Mac) | reaches step 3; the page has no Approve row | "Turn On Alerts" with a Keychain failure keeps the page |
| The phone's page, iPhone | iPhone steps, Copy Topic, Alert setup later | no `ntfy://` link shown; a server with a path |
| The phone's page, Android | the `ntfy://` link | a server with a path falls back to both lists |
| The phone's page, other | both lists | an empty user agent |
| Alerts | a moment switch on sends for both agents | off for both sends for neither; paused sends nothing, the test included |
| Approval, Claude | practice allow, install succeeds, switch on, `decide.sock` listening | every row of 4.6 step 4; install fails; paused; by hand |
| Approval, Codex | no row | `setApprovalEnabled(true, "codex")` is not reachable from the page |
| Hook entries | install on, uninstall off, uninstall both on unpair | a runner failure is shown and never leaves the switch on |
| Snapshots | every state in 4.2, 4.3, 4.5 and 4.6 has a committed shot | no shot uses a provider logo or a real QR |

### 8.2 Gates

`swift build -c release` with zero warnings; `scripts/test.sh` green twice with a non-zero test
count; `node --test docs/remote/`; snapshots rendered and each changed image opened; hosted CI
green on the exact head; the independent review with no high finding.

### 8.3 On a real phone (the owner, after install; recorded in the queue item)

None of this can be shown by a test, and every row is unverified until done:

1. iPhone, default browser: pair, subscribe, test alert arrives.
2. Android: the same, with the one-tap subscribe.
3. Each: the practice request, opened from the alert, approves and turns the switch on. This is
   also the first evidence for relay fact N10 (a tapped alert opens the pairing browser).
4. Each: locked Mac, a real edit request, approved from the phone, lands in the session (S2).
5. A deliberate wrong browser shows "This browser isn’t paired".
6. Unpair, then a new session: no await entry in `~/.claude/settings.json`.

## 9. Risks

| # | Risk | Handling |
|---|---|---|
| 1 | On iOS a tapped alert may open a browser view that does not share storage with the one that paired (N10, unverified). Then approvals work only from a bookmark. | The practice request finds it on the user's own phone before the switch turns on, and the not-paired text says where to look. If 8.3 step 3 fails on iOS, the phone's steps gain "add this page to your Home Screen" and the practice line says to open it from there. That is a copy change, decided after the check. |
| 2 | The hold keeps a QR on screen for its full two minutes when the user walks away. | It did already whenever the pointer rested on the island. The limit and the screen-share protection are unchanged. |
| 3 | The practice path is new code beside the path that answers hooks. | Its own waiter and `finish`; the cross-talk tests in R7-3; the review brief. It is H3 because it is not the architect's call alone. |
| 4 | G2 flattens a record that differed by agent the first time a moment switch is clicked. | Accepted. Only records saved since #32 can differ; nothing changes until a click. |
| 5 | R7-4 and R7-5 edit the most contended files in the repo while four PRs are open. | They wait for #42 to #45 and branch from the `main` that holds them. R7-5 follows R7-4 through `main`, never beside it. |
| 6 | The store links may be wrong or change. | Taken from ntfy's own docs at build time; the text "Get the free ntfy app" still stands without them. |
| 7 | 488 pt of Phone page on a notch-less or external display (#42). | R7-4 renders on top of #42 and includes a no-notch shot of the paired page. |
| 8 | Main-actor tests starve in the full parallel run (relay 5.1.6 risk 1). | No wall-clock waits; the full gate twice, not a filtered run. |
| 9 | Adding `node` to `scripts/test.sh` fails a machine without it. | It fails loudly with the install command. Hosted macOS runners carry node; a sandbox that lacks it reports the step as not run. |
| 10 | R7-5 turns approvals on, and a local answer does not end a hook (relay S2 B), so without the coordinator's new end conditions a request would linger on the phone after the Mac answered it. | R7-5 does not merge until R7-3 carries them (relay WP-R7, requirements 3 and 4). R7-1 to R7-4 are useful alone: the pairing flow and the Phone page ship, and the Approve row simply is not there. |

## Decisions recorded (2026-12-07)

- H2: decided yes by the lead. The Compare step restarts the 120 s limit when the number appears.
- H3: decided yes by the lead. Approve from Phone turns on only after a practice request is approved on the phone. The practice request runs nothing. While approval is off, the only reply the Mac listens for is the practice request's own.
- H1: decided. Spikes S2 (Claude Code 2.1.337) and S5 (Codex CLI 0.174.0) ran on 2026-12-07 and passed; the results are in the relay plan under WP-R0.
  - Claude's approval switch is offered and its 300 s wait stands. Codex's switch is offered, so A1 shows a Codex row, and its 120 s wait stands.
  - A local answer does not end the hook: Claude runs it to its own end and ignores its late `allow`. WP-R7-3 therefore adds to `ApprovalCoordinator` the end conditions in relay WP-R7 (requirement 3). A waiting request ends with no decision, logged as the existing `local_answer` audit entry, when its session produces the matching `PostToolUse`, the denial, `Stop`, `UserPromptSubmit` or `SessionEnd`. The phone then shows the request as answered on the Mac.
  - Codex only: its own prompt is hidden while the hook is held, so when presence flips from away to present every waiting Codex request ends with no decision (relay WP-R7, requirement 4); Codex shows its own prompt within 1 s.
  - The practice request is unaffected: it involves no hook, so neither end condition applies to it.
