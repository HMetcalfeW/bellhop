# Bellhop: the settings menu

Three work packages for Sonnet builders: two in parallel, then one. The playbook
(`~/.claude/skills/playbook/SKILL.md`) binds every builder: stage only, never commit, tests for
the positive and the negative case, no files outside the package.

This plan sits on `docs/plans/bellhop-quiet-style.md` (the "quiet plan") and
`docs/plans/bellhop-sound-settings-taste.md` (the "taste plan"). It turns the in-island settings
from one page of sounds into a menu with pages, in the grouped style of iOS Settings and macOS
System Settings. It changes how settings are laid out and reached. It does not change what any
setting does.

Positions: **x** is measured from the island body's left edge (the body is 560 pt wide), **y**
from the bottom of the notch band.

## 0. Decisions on record

Owner (verbatim where quoted):

1. "The settings menu should be a full menu like Apple normally does and we should have sound a
   submenu with options."
2. "The taste of this island should be very Apple native and Apple styled… I would like to see
   mockups."
3. Earlier: "I'd rather have a settings widget vs. a settings dropdown" (settings live inside the
   island, not in an `NSMenu`); the old look was "too AI"; "emojis are goofy".
4. 2026-12-06: "The Claude code icon is gray and not orange; we should use the actual provider
   ICON." Installed provider icons are drawn in their real colours. This replaces the quiet
   plan's A3; another builder is making that change in `Marks.swift`, and no package here edits
   that file. Fallback glyphs stay monochrome. Committed renders still hold no third-party logo.
5. 2026-12-06, after seeing variants A and B: "Colored settings icons". The root's category
   tiles follow System Settings: a white glyph on a solid coloured tile. This overrides the
   neutral tiles this plan first chose (S2).

Lead decisions after the independent design review (2026-12-06, "revise then build"), binding
here: the switch's knob is always white, on a graphite track (S17); the Phone row is hidden until
the feature ships (S11); on Hooks only the switch is a target and switching off asks first (S9);
the library's text tabs go and Playlists becomes a row (8.3); the arrows scroll the highlighted
row into view (S19); the leave rule is held after a page change shrinks the island (S6);
`Hooks.run` hands back its result and both agents' statuses are read when settings open (S20);
the Sounds row layout stays (S7). The review's ninth finding is kept as designed (R13).

Architect decisions. Every row is `architect decided` unless it cites the owner or the lead; none
needs Hunter.

| # | Decision | Why |
|---|---|---|
| S1 | **Settings are inset groups on black.** A group is `fillRaised` (`#1C1C1E`) with a 12 pt radius, 10 pt in from the island's sides; rows inside are separated by hairlines. | It is iOS's dark grouped list exactly: black background, `#1C1C1E` cells. The quiet plan's black surface needed no change to become one. The radius is concentric with the island's (22 − 10). |
| S2 | **Colour is never decoration, except settings tiles, which follow System Settings** (owner decision 5). Colour appears in a state's dot, in a real product's own icon (decision 4, and Bellhop's icon on About) and in the root's category tiles. Tile hues are Apple's for the row: Sounds systemPink `#FF2D55`, General and About grey `#8E8E93`. Hooks is systemIndigo `#5E5CE6`, not Apple's link blue. A setting that needs you carries an amber dot beside its words, a failed one a red dot; nothing is green or blue for being fine. | The owner's call, with one nudge. Apple's link blue is `#0A84FF`, exactly the island's working colour, and Hooks is the one row that reports a status beside its value: a state-coloured tile on the status row reads as status (`variants/B`). Indigo keeps the family and is no state's hue. Pink stays although the root can show a red failure dot: the owner named it, the dot is 6 pt with words after it, and the tile is 24 pt at the far end of another row (R9). Tiles appear on the root only. A fallback glyph is a stand-in for a product icon, not a category, and stays grey. When Phone returns it takes Apple's green. |
| S3 | **Drill-down, not a sidebar.** One column; a row with a chevron opens a page. | The owner asked for Sounds as a sub-menu. A sidebar (`variants/C`) leaves 380 pt for the page: the sound's artist, the picker and the clip editor no longer fit, and the picker would still drill, so there would be two kinds of navigation. |
| S4 | **The header is a back disc and the page's title.** Left of the camera: a 24 pt raised disc with a chevron, then the title of the page you are on. Right of the camera: the slot crumb, in the picker and the editor only. | "‹ Settings" as one label means "go back to Settings" on iOS, which is wrong when you are on Settings. A separate disc and title is what System Settings and iOS 26 do, and it reads the same at every depth. |
| S5 | **The gear becomes the same disc.** In the session header the gear is a 24 pt raised disc ending at x 540. Nothing else in the session list changes. | The gear and Back are the island's two header buttons and now share one shape. Grouping the session rows was rendered and rejected (`variants/H`): large grey cards stop the island reading as part of the notch, and live content in the Dynamic Island sits on black. |
| S6 | **Two page heights: 216 and 488.** Root, Hooks, General and About are 216 pt; Sounds, the picker and the editor are 488. A page is never shorter than the page that leads to it. **After a page change makes the island shorter, the leave rule is held until the pointer is next inside the island** (lead decision; section 7). Replaces the one 480 pt size. | At one height the root is mostly empty (`variants/E`). A height per page would shrink the island under a click. With "never shorter than its parent" only Back shrinks it, and the back disc is at the top. A keyboard Back, though, leaves the pointer where it was, possibly below the new bottom edge, and the leave timer would close an island still in use; holding the rule until the pointer returns fixes that, and a click outside, Esc and the hot key still close it. 488 gives the Sounds page a 16 pt foot; the panel is already 658 pt tall, so nothing else moves. |
| S7 | **The Sounds rows keep the taste plan's columns** (moment in secondary, then the sound in primary with its source as meta), inside groups, with a chevron. | The system's form row (label left, value at the far right) was rendered (`variants/F`): the sound sits 350 pt from its moment and the artist has to come before the title. The label-then-value column is iOS Contacts' idiom and keeps taste decisions D2, D3 and D14. |
| S8 | **The play glyph moves into the mark column.** A slot's dot becomes a play disc while its row is highlighted. Space plays the highlighted slot. | A play triangle beside a disclosure chevron is two right-pointing glyphs. Music on macOS swaps a track's number for a play button on hover; Space to preview is Finder's. |
| S9 | **Hooks are a switch per agent, and only the switch is the target.** On means installed. Switching off asks first, in the row: "Turn off Claude Code hooks?", Cancel, Turn Off. "Repair" appears only when something is wrong and runs the existing install. (Lead decision for the target and the confirmation.) | Login Items' idiom: it says the state without a status sentence. The row is not a target because a stray click on a 540 pt row would edit `~/.claude/settings.json`. Off asks because it blinds Bellhop to that agent; on does not, because it is what the user came to do and one switch undoes it. Install, remove and reinstall are the same commands as today (section 2). |
| S10 | **Quit is on About, last.** The right-click menu keeps its Quit. | The root is for navigation; iOS keeps the session-ending row at the foot of a sub-page. One stray click on the root cannot quit. |
| S11 | **No Phone row until the phone relay ships** (lead decision). The root is Sounds / Hooks, General / About. The Phone page stays specified (8.8) for a later package; WP1 to WP3 add no row, route or flag for it. | A dimmed "Coming soon" row is an advert in a settings list, and the system does not ship them. |
| S12 | **General holds what exists:** Open at login, Open on hover, the hot key (shown, not editable), and one new preference, Keep history open. Choosing a display is not built. | Launch at login and hover are in the right-click menu today. The hot key is fixed in code; a recorder is its own feature. The app has no screen-choice behaviour to configure. |
| S13 | **Esc goes back one level.** In a focused field it first drops the focus; on the root it returns to the sessions; in the session list it closes the island, as today. Left arrow is Back too. | Four levels deep, an Esc that closes everything throws away the place. The hot key and a click outside still close the island from anywhere. |
| S14 | **No `NSMenu` inside settings.** A choice from a short set is a switch, a segmented control or a page of ticked rows. | The owner's "widget, not dropdown". |
| S15 | **The island's shadow is drawn on the flattened island** (`compositingGroup()` before `shadow`). | Without it SwiftUI shadows every element by itself: a white tile greys under its own glyph. Measured on the pairing mock-up: the tile's centre was 203 where it should be 255. |
| S16 | **The right-click menu is left as it is.** | It is the fallback when settings cannot open, and trimming it is a separate decision. |
| S17 | **The switch is graphite with a white knob** (lead decision). On: track `#8E8E93`, knob at the right. Off: track `fillControl`, knob at the left. The knob is white in both. Replaces the taste plan's white track and black knob. | Every system switch has a white knob; the inverted one read as custom. Graphite is macOS's own accent option, so a grey on-track is native and stays clear of the state hues. White on `#8E8E93` is 3.3:1 and the two tracks differ by 3.5:1: on and off are told apart by position and by tone. |
| S18 | **The editor's Play and Use buttons sit in the foot**, 16 pt above the island's bottom edge (the review left the choice open). Replaces taste D18. | The page is 488 tall whatever it holds. Under the form the buttons left 180 pt of dead black beneath them and moved 24 pt whenever the overview appeared (`variants/K`). In the foot they are where a sheet keeps its actions, the default at the trailing edge, and they hold one position in every editor state, with the status line directly above. The space between the form and the buttons is where a zoomed waveform would go. |
| S19 | **The arrows reach every row of a list and scroll it into view** (lead decision). The key order comes from the model, not from what is on screen. | A highlight that stops at the last visible row makes the keyboard useless in a list of forty. The list is lazy, so rows off screen have no geometry to order by. |
| S20 | **`Hooks.run` hands its exit code and output to its caller, and both agents' statuses are read every time settings open** (lead decision), not when the Hooks page opens. | The root's Hooks value is a status and must be right before anyone opens the page. Today the runner drops the result, so the event count could not be shown at all. |

## 1. Goal

The gear opens a settings menu that reads as Apple's own: grouped rows on black, a back disc and
title beside the camera, Sounds as one page of it, and Hooks, General and About as the others.

## 2. Non-goals: what is deliberately not changed

- **Sounds behaviour.** Every existing `SettingsAction` and `SettingsEffect`, what each control
  does, click-to-hear, the drags, holds, the cooldown, sources, the network, stored data, the clip
  rules. Everything in the taste plan's section 2 still holds.
- **The openURL allow-list** (https `music.apple.com` only) and `SettingsServices.open`. The
  GitHub row does not go through it: it opens one compile-time constant (8.7).
- **Hooks logic.** `bellhop-hook install`, `uninstall`, `status`, `codex-install`,
  `codex-uninstall`, `codex-status`, `CodexHooks`, `CodexHookState` and its exit codes. Settings
  call the same routines the right-click menu calls. The one change is that `Hooks.run` passes
  the command's exit code and output on instead of dropping them (S20).
- **The leave rule**, except the hold after a shrink (S6): leaving the island still closes it
  after `Motion.collapseExpanded`, and `SettingsServices.leaveCloseMayStart` is not edited.
- **The focus rule.** The island takes key only after an explicit click or the hot key
  (`KeyPolicy.canBeKey`); a gear press promotes a hover-opened island, as today.
- **The session list**, except the gear's disc: rows, sections, sizes, hit targets, the header's
  words, the history footer.
- **The right-click menu** (S16), the hot key's combination, the panel's size, `Metrics`.
- **The quiet plan's tokens and gates** (one hover fill, no gradients, no opacity literal outside
  `Theme.swift`; hue only in dots and, since decisions 4 and 5, in real icons and the root's
  tiles).
- **`Marks.swift`.** Provider icons are drawn by `HarnessIcon` as it stands after decision 4.
- Not built here: the Phone row, page and pairing (8.8), a hot-key recorder, a display chooser,
  a light appearance, a zoomed waveform, arrow-key reach for segments and buttons.

## 3. Directions explored

Rendered on one build; all in `variants/` (section 14).

| Variant | What | Verdict |
|---|---|---|
| **Final** | Inset groups, System Settings' coloured tiles, values and chevrons at the right | **Chosen** (S1; tiles by owner decision 5). |
| A | The same with neutral grey tiles (`#636366`), healthy and with a hook problem | The architect's first choice and the review's; overruled by the owner. The alternative if colour tires. |
| B | Coloured tiles with Apple's link blue on Hooks | Rejected for indigo (S2): the tile is the working dot's colour, on the row with the status dot. |
| C | Two panes: a sidebar of categories and the page beside it | Rejected (S3). |
| D | No groups: rows on black with hairlines, a plain chevron for Back | Quiet, but it is the old page with icons, not a menu "like Apple normally does". |
| E | Chosen look at the one 480 pt height | Most of the root is empty. Rejected (S6). |
| F | Sounds rows as form rows, value at the far right | Rejected (S7); the review agreed. |
| G | Session list with today's plain gear | Rejected for the disc (S5). |
| H | Session sections as inset groups | Rejected (S5). |
| I | Session list with no provider icon installed | Not a choice: what the fallback glyphs look like beside the disc. |
| J | Neutral tiles at `#3A3A3C` | The first render; the review found them pressed-in. `#636366` reads as an object on the group (A). |
| K | The editor with Play and Use under the form | Rejected (S18). |
| future-phone, future-phone-pair | The Phone page and pairing | Reference for 8.8; not in this build. |

## 4. Information architecture

```
Sessions  (gear)
└─ Settings                          216
   ├─ Sounds            On | Off     488
   │  ├─ Play sounds, volume
   │  └─ Claude / Codex / Other agents × Needs you / Finished / Error
   │     └─ Sound  (Built-in | My files | <library> | Search)   488
   │        ├─ Playlists  (a library tab only)                  488
   │        │  └─ <a playlist>                                  488
   │        └─ Clip                                            488
   ├─ Hooks             summary      216
   │  ├─ Claude Code    switch, Repair
   │  └─ Codex          switch, Repair
   ├─ General                        216
   │  ├─ Open at login, Open on hover, Keep history open
   │  └─ Hot key        ⌃ ⌥ B
   └─ About             version      216
      ├─ GitHub, License
      └─ Quit Bellhop
```

- Groups on the root: what Bellhop does to reach you (Sounds); how it runs (Hooks, General);
  About. No group headers on the root. Phone, when it ships, joins Sounds' group.
- Each root row shows its current value where one exists, so the root doubles as a status page:
  a broken hook is visible one click from the session list.
- The gear opens the root, or the page settings were on when the island last closed (the model
  already keeps its route; unchanged).
- Routes: `SettingsRoute` gains `root`, `hooks`, `general`, `about`. `main` stays the name of the
  Sounds page so existing tests keep their meaning. Back from `main`, `hooks`, `general` and
  `about` goes to `root`; Back from `root` closes settings. Playlists and an open playlist are
  states of `picker` (the taste build's `showsPlaylists` and `openPlaylist`), not routes; Back
  steps out of them first (8.3).

## 5. Tokens and metrics: the delta from the quiet plan

| Token | Value | Change |
|---|---|---|
| `fillRaised` | `#1C1C1E` | Unchanged value. New uses: the inset group, the field, the segmented track, the header discs, a button on black. |
| `fillControl` (new) | `#3A3A3C`; `#48484A` under Increase Contrast | Off switch track, selected segment, key cap, slider track, a button inside a group. One step above the group, as the group is one step above black. |
| `fillSwitchOn` (new) | `#8E8E93` | The on switch's track (S17). The same under Increase Contrast: a lighter track would cost the white knob its contrast. |
| `knob` (new) | `#FFFFFF` | The switch's knob, on and off. |
| `tileSounds`, `tileHooks`, `tileNeutral` (new) | `#FF2D55`, `#5E5CE6`, `#8E8E93` | The root's category tiles (S2), under a white glyph: 3.6:1, 5.1:1 and 3.3:1. `tileNeutral` is General's and About's. |
| `fillTile` (new) | `#636366` | A fallback glyph's tile inside a group: Hooks with no provider icon installed. White glyph 5.9:1. |
| `hairline` | white 10 %, 0.5 pt; white 20 % under Increase Contrast | Regains a use: between rows of a group. |
| `fillHover` | white 6 % | Unchanged. In a group it covers the row edge to edge and is clipped by the group's corners. |
| `fillStrong` | `#2C2C2E` | Loses the slider track and the switch; keeps the overview's viewport. |
| Text levels | unchanged | On the group fill: primary 14.5:1, secondary 6.8:1, tertiary 4.6:1. In a highlighted row tertiary text is drawn at secondary (6.2:1; tertiary there would be 4.3:1). |
| State hues | unchanged | Extended use: a 6 pt dot beside a status' words. Amber: needs you. Red: failed. Neither coloured tile (`tileSounds`, `tileHooks`) equals a state colour. |
| Icons | real colours | Installed provider icons (decision 4) and the app's own icon. Fallback glyphs: white on `fillTile` in a group (on `fillRaised` in the session list, as today; `Marks.swift` is untouched). |

Type (SF Pro): header title 13 semibold primary; row label and value 13 regular (the taste plan's
12 becomes 13, the system's body size); second line, meta, notes and footers 11 regular; group
header 11 semibold tertiary; buttons and segments 12 semibold (unselected segment 12 medium); key
caps 12 medium. Digits tabular. SF Mono only where the taste plan has it.

Metrics (new `SettingsGrid`; all multiples of 8 except the inherited 10 pt inset and control
sizes):

| Thing | Value |
|---|---|
| Group | x 10 to 550, radius 12 continuous, `fillRaised` |
| Row padding | 10 each side: content runs x 20 to 540 |
| Rows | 32; 40 for root rows and the two master rows of Sounds; 48 for two-line rows |
| Group header | 24 pt block, text at x 20, 6 pt above the group |
| Gaps | 8 above the first group; 8 before a headed group; 16 between unheaded groups; 16 foot |
| Separator | 0.5 pt `hairline`, from the row's text edge to x 550; none under the last row |
| Symbol tile | 24, radius 6, the row's tile colour; glyph 12 medium, white; text edge at x 56 |
| Mark column | 16 wide at x 20 (dot, check, glyph centred on x 28); text edge at x 44 |
| Chevron | `chevron.right` 10 semibold tertiary, ending at x 540; a value ends 8 pt before it |
| Switch | 32 × 20, knob 16 inset 2 (was 28 × 16) |
| Header disc | 24, in a 28 pt target |
| Page heights | `SettingsLayout.compact` 216, `SettingsLayout.full` 488 (was `height` 480) |

## 6. Shared pieces (the kit)

- **Group** `SettingsGroup(header:footer:separatorInset:)`: rows stacked with no spacing, each
  drawing its own bottom hairline as an overlay so row heights stay whole. Footer: 11 regular
  tertiary at x 20, 6 pt under the group, line spacing 2.
- **Row** `SettingsRow(height:hot:)`: full group width. Highlighted (pointer or keyboard):
  `fillHover` edge to edge. The whole row is the target unless a control inside is one.
- **Menu row**: tile, 12 pt, title, spacer, optional dot (6 pt, 6 pt before the value), value in
  secondary, chevron. The tile does not change when the row is highlighted.
- **Switch** (S17): on, track `fillSwitchOn` with the knob at the right; off, track `fillControl`
  with the knob at the left; the knob is `knob` in both; moves over `Motion.rowHover`. Dimmed: the
  whole switch at 40 %. A switch row toggles from anywhere on the row, except on Hooks (8.5).
- **Confirm line** (Hooks only): a 48 pt line under the row it belongs to, in the same group with
  no hairline between the two and 8 pt under it. The question, 13 regular primary at x 56; under
  it the consequence, 11 regular secondary; at the right "Cancel" (button in a group) and the
  action (small primary button), 8 pt apart, ending at x 540.
- **Slider**: the taste plan's strip with a `fillControl` track.
- **Segmented control**: track x 10 to 550, 28 tall, radius 8, `fillRaised`, 2 pt padding;
  equal-width segments 24 tall, radius 6. Selected: `fillControl`, 12 semibold primary. Others:
  12 medium secondary; pointer on one: `fillHover`.
- **Field**: x 10 to 550, 28 tall, radius 8, `fillRaised`; glyph in the mark column, text at
  x 44, 13 regular. Glyph rules as taste D9.
- **Button in a group**: 24 tall, radius 6, `fillControl`, 12 semibold primary, 12 pt side
  padding; highlighted: a stacked `HoverFill`. **Button on black**: 28 tall, radius 8,
  `fillRaised`. **Primary button**: unchanged (white, black label, 28 tall, radius 8); its small
  form, inside a group, is 24 tall with radius 6.
- **Key cap**: 22 × 22 minimum, radius 5, `fillControl`, 12 medium primary.
- **Check**: unchanged (`checkmark` 10 bold primary in the mark column).
- **Header disc**: `fillRaised` circle, glyph secondary; pointer on it: glyph primary over a
  stacked `HoverDisc`.
- **Status dot**: 6 pt, always followed by words that say the same thing.

## 7. Navigation, sizes and motion

**Header band** (in the notch band, every page). Back disc at x 20 to 44 with `chevron.left`
10 bold; title at x 56, 13 semibold primary; on the far side of the camera, in the picker and the
editor, the taste plan's crumb unchanged (6 pt moment dot, 6 pt, `Codex · Finished` 12 semibold
secondary, ending at x 540). The disc is the Back target; the title is not. Titles: "Settings",
"Sounds", "Sound" (the picker), "Playlists", a playlist's name, "Clip" (the editor), "Hooks",
"General", "About". A title ends by x 172 and truncates at its tail.

The crumb names the agent by `SoundAgent.label`. If the crumb is wider than 160 pt (it is for
"Other agents · Needs you"), it uses "Other" for that bucket.

**Session header.** The gear is `gearshape` 13 pt secondary in a `fillRaised` disc, x 516 to 540;
pointer on it: primary over a stacked `HoverDisc`. The count's words end 8 pt before the disc.
The 28 pt target stays centred on the glyph.

**Sizes.** `Metrics.bodySize(.expanded, …)` returns `notch.height + SettingsLayout.height(for:
route)`: `compact` for `root`, `hooks`, `general`, `about`; `full` for `main`, `picker`, `clip`.
The frame is applied by the routine `set(_:opener:)` and the history toggle already use.

**The leave rule after a shrink (S6).** When a route change makes the body shorter (Back from a
488 pt page, by pointer or by key, or leaving settings for a shorter session list), the
controller sets `leaveHeld` and re-reads the pointer against the new body. While `leaveHeld` is
set, a pointer outside the island does not start the leave timer and a timer already running does
not close the island. The first pointer sample inside the island clears it, and from then on
leaving closes the island as today. It is also cleared whenever the island collapses. A click
outside, Esc on the sessions and the hot key close the island whether it is set or not. A route
change that keeps or grows the height never sets it. `leaveHeld` lives in the controller, next to
its own `leaveCloseMayStart`; `SettingsServices` is not edited.

**Motion.** No new timing constants; one distance, `Motion.pageShift` = 12.

| What | How |
|---|---|
| Forward | The old page fades out over `contentOut` while moving 12 pt left; the new one fades in over `contentIn` from 12 pt right. |
| Back | The mirror image. |
| Height | `Motion.open` when the island grows, `Motion.close` when it shrinks, in the same transaction as the page change. |
| Title | Crossfades over `contentIn`. The disc does not move. |
| Switch, segment, highlight | `Motion.rowHover`. |
| Reduce Motion | Pages crossfade with no shift; the height changes without a spring. |

## 8. Per-screen specs and exact copy

Reference renders are named in each heading (section 14).

### 8.1 Settings, the root (`01-settings`, `02-settings-hover`, `03-settings-hooks-need-repair`)

| y | Row | Tile | Value |
|---|---|---|---|
| 8–48 | Sounds | `speaker.wave.2.fill` on `tileSounds` | `On` or `Off` |
| 64–104 | Hooks | `link` on `tileHooks` | see below |
| 104–144 | General | `gearshape.fill` on `tileNeutral` | none |
| 160–200 | About | `info` on `tileNeutral` | the short version, `0.1.0` |

Four rows in three groups and a 16 pt foot: 216. Separators start at x 56. Hooks value, first match wins:

| State | Value |
|---|---|
| Either agent still being checked | `Checking…` |
| Any agent failed (Codex `error`, a Claude command that exited non-zero) | red dot, `Codex failed` / `Claude Code failed` |
| Codex `needsReload` | amber dot, `Restart Codex` |
| One agent needs repair (Claude with some but not all events; Codex `untrusted`) | amber dot, `Codex needs repair` / `Claude Code needs repair` |
| Both need repair | amber dot, `2 need repair` |
| Neither installed | amber dot, `Not installed` |
| Otherwise | the installed agents by name: `Claude Code, Codex`, `Claude Code` or `Codex` |

Codex `trustUnknown` counts as installed and fine on the root; its page says more (8.5).

Both statuses are read every time settings become visible: the gear, and the island opening onto
a settings page it kept. They are read again after each hook command. `Checking…` shows only
until the first answers of the app's run; a later read keeps the last value on screen until the
new one arrives (8.5 has the calls).

### 8.2 Sounds (`04-sounds`, `05-sounds-hover`, `06-sounds-off-back-hover`)

| y | What |
|---|---|
| 8–48 | "Play sounds", 13 regular primary; the switch ending at x 540. |
| 48–88 | Volume: `speaker.fill` 11 pt tertiary in a 16 pt box at x 20; the strip from x 44 to 512; `speaker.wave.3.fill` in a 20 pt box ending at 540. Off: the row at 40 % and the first glyph `speaker.slash.fill`. No percentage (taste D5). |
| 88–120, 216–248, 344–376 | Headers "Claude", "Codex", "Other agents". |
| 120–216, 248–344, 376–472 | Three 32 pt slot rows each. |

A slot row: the moment's dot centred on x 28; the moment in 13 regular secondary from x 44; from
x 124 the sound in 13 regular primary and its meta in 11 tertiary 8 pt after, fitted by taste D14;
the chevron. Separators start at x 44. "None", a missing sound and every meta string are as in the
taste plan's section 6.

The mark column (x 10 to 44, the row's height) is the `.playSlot` target; the rest of the row is
`.editSlot`. While the row is highlighted the dot is replaced by `play.fill` 9 pt primary in a
22 pt `fillHover` disc. A silent slot keeps its dot and its column is part of the row.

### 8.3 Sound, the picker (`07-sound-picker`, `08-sound-picker-library`, `09-sound-picker-playlists`)

| y | What |
|---|---|
| 8–36 | The segmented control: Built-in, My files, each library's title, Search. |
| 44–72 | The field. Placeholders unchanged. |
| 80– | The list, to the island's bottom edge, scrolling. Groups 8 pt apart. |

- **Built-in.** A group of the fixed rows "None" and "Default" (meta: the default's name); then a
  headed group per root. Row: check, name at x 44, trailing note or the "Clip…" link.
- **My files.** A group holding "Choose a file…" (`folder` in the mark column); then "Saved
  clips" as a headed group; rows as taste 5.6.
- **Library.** No text tabs under the segmented control. The list opens with a group of one
  row, "Playlists", with the number of playlists in secondary and a chevron (`.libraryPlaylists`,
  now `inList`; absent when the library has no playlists or the field holds text). Then the songs,
  a group headed "Songs". Song rows start at x 20: title, artist as meta, trailing note.
- **Playlists** is a pushed page, not a tab: the title is "Playlists" and there is no segmented
  control. The field is at y 8–36 ("Filter playlists") and the list starts at 44: one group, a
  row per playlist with its song count and a chevron (`.libraryPlaylist`). An open playlist is
  the same page under the playlist's name: field "Filter songs", one group of song rows. The
  crumb stays. Back steps one level: playlist, Playlists (`.libraryPlaylists`), the library's
  songs (`.librarySongs`), Sounds.
- **Search.** Results in a group headed "Apple Music previews".
- Notes ("No matches", "Searching…", the search hint, a blocked library's message and button)
  sit on black at x 20, not in a group. Copy unchanged.

### 8.4 Clip, the editor (`10-clip-editor`)

| y | What |
|---|---|
| 8–56 | The heading, as taste 5.9: title over meta at x 20, the store link ending at 540. |
| 64–192 | One group: the waveform (64–168, bars and the framed window as taste D7, edge to edge of the group) and under it the time line (168–192; ends at x 20 and 540 in tertiary, the range centred in secondary). |
| 200–264 | One group: "Length" and "Fade", 32 pt rows: label 13 regular primary in a 64 pt column at x 20, the strip to x 484, the value 13 regular secondary right-aligned ending at 540. |
| 408–436 | The status line at x 20, only after a failed export. |
| 444–472 | "Play" (button on black, `play.fill`) from x 10; "Use for Codex · Finished" (primary) ending at x 550. The same place in every state of the editor (S18). |

A source longer than 30 s adds the overview as the first 24 pt of the waveform group (a 16 pt
strip, 4 pt above and below, x 20 to 540); the groups under it move down 24 and the buttons do
not move. Loading and cannot-be-clipped states are as taste 5.9, with the message on black at
x 20. Between the form and the buttons the page is empty; a zoomed waveform would go there.

### 8.5 Hooks (`11-hooks`, `12-hooks-need-repair`, `13-hooks-turn-off-confirm`, `14-hooks-nothing-installed-fallback-glyphs`)

One group, two 48 pt rows (8–56, 56–104), separator from x 56. A row: the provider's icon at
24 pt in its real colours (`HarnessIcon`, unmodified); when none is installed, and in snapshots,
the kit's symbol tile on `fillTile` with `AgentIcon.fallbackSymbol`, chosen by asking
`AgentIcons.found(agent:)` so `Marks.swift` is not touched. Name 13 regular primary at x 56;
under it the status, 11 regular; at the right the switch ending at x 540 and, when offered,
"Repair" (button in a group) ending 12 pt before it. Footer: "Restart sessions that were open
before the hooks were installed."

**Targets.** The switch (in a 44 × 32 target centred on it) and "Repair" are the only targets.
The row is not one: the pointer does not highlight it and a click on it does nothing. The
keyboard highlight is drawn on the row, and Return or Space there acts as a click on the switch.

**Turning off asks first.** A click on a switch that is on does not run anything; it opens the
confirm line under that row and the switch stays on, because the hooks are still installed.

| | Claude Code | Codex |
|---|---|---|
| Question | `Turn off Claude Code hooks?` | `Turn off Codex hooks?` |
| Consequence | `Bellhop will stop seeing Claude sessions.` | `Bellhop will stop seeing Codex sessions.` |
| Buttons | `Cancel`, `Turn Off` | `Cancel`, `Turn Off` |

"Turn Off" runs the uninstall and closes the line; the row then reads `Removing…`. "Cancel", Esc,
Left, a second click on the switch, moving the keyboard highlight to another row, and leaving the
page each close it and change nothing. Return, while the line is open, is "Turn Off". One line is
open at a time; opening the other row's closes this one. The rows below move down 56 pt over
`Motion.rowHover` (no movement under Reduce Motion); the page's height does not change (two rows,
one line and the footer end at y 180). Turning a switch on, and "Repair", do not ask.

| Agent state | Status line | Switch | Repair |
|---|---|---|---|
| Claude, all events | `13 of 13 events`, tertiary | on | no |
| Claude, some events | amber dot, `9 of 13 events`, secondary | on | yes |
| Claude, none | `Not installed`, tertiary | off | no |
| Codex `active` | `Trusted`, tertiary | on | no |
| Codex `untrusted` | amber dot, `Not trusted`, secondary | on | yes |
| Codex `needsReload` | amber dot, `Restart Codex to load them`, secondary | on | no |
| Codex `trustUnknown` | `Installed · trust not confirmed`, tertiary | on | yes |
| Codex `notInstalled` | `Not installed`, tertiary | off | no |
| Codex `error` | red dot, `Couldn’t read hooks.json`, secondary | off | yes |
| Either, `unknown` | `Checking…`, tertiary | off, at 40 % | no |
| Either, a command running | `Installing…` or `Removing…`, tertiary | at 40 %, not a target | no |
| Claude, a command exited non-zero | red dot, `Couldn’t update settings.json`, secondary, until the next status | as read | yes |

Switch on: `install` / `codex-install`. Switch off, once confirmed: `uninstall` /
`codex-uninstall`. Repair: the install command again.

**Reading the statuses (S20).** `Hooks.run(_:completion:)` calls its completion with the
command's exit code and output (`(Int32, String)`, what `Run.detached` already hands it) and
still logs a failure; `IslandController.runHooks` takes the same shape. Claude: the controller
runs `status` and builds `ClaudeHookStatus(output:exitCode:)` from
`Bellhop hooks: n/13 events installed`; after `install` or `uninstall` returns, a non-zero exit
is the `failed` row and anything else is followed by a fresh `status`. Codex:
`codexHooks.refresh(force: true)`, which publishes through `onChange` as it does today;
`CodexHooks.swift` is not edited. Both are asked for when settings become visible (8.1), never on
entering this page.

### 8.6 General (`15-general`)

| y | What |
|---|---|
| 8–104 | A group of three switch rows: "Open at login" (`SMAppService.mainApp`), "Open on hover" (`Prefs.hoverOpen`), "Keep history open" (new `Prefs.keepHistoryOpen`, off by default: when on, the history section starts open each time the island opens). |
| 120–152 | A group of one row: "Hot key", and at the right the key caps `⌃` `⌥` `B`, 4 pt apart, ending at x 540. Not a target. Footer: "Opens and closes the island from any app." |

A display chooser, when the app has one, is a fourth row of the first group.

### 8.7 About (`16-about`)

| y | What |
|---|---|
| 16–56 | The app's own icon at 40 pt at x 20, in its own colours (`NSApp.applicationIconImage`, drawn at 46 pt to offset the icon's transparent margin). Snapshots and tests, which run without a bundle, draw `bell.fill` on a `fillRaised` tile. "Bellhop" 13 semibold primary at x 72; under it `Version 0.1.0 (1)` 11 tertiary, from the bundle. |
| 72–136 | A group: "GitHub" with `arrow.up.right` 10 semibold tertiary at the right; "License" with the value `MIT`, not a target. |
| 152–184 | A group of one row: "Quit Bellhop", 13 regular primary. Not red. |

The GitHub row opens `AboutInfo.repositoryURL`, a constant holding the https form of the
repository's `origin` remote, through its own effect (`.openRepository`). It never takes a URL
from data, so the allow-list is not involved and is not widened.

### 8.8 Phone: specified, not built (`variants/future-phone`, `variants/future-phone-pair`)

No package in this plan builds or shows it (S11). It is kept as the reference for a later
package, cut when the phone relay ships and shown only while that feature is switched on; the
switch is the relay plan's to define, and nothing here adds one.

The root row: "Phone", `iphone` on Apple's green (`#30D158`), second row of Sounds' group, value
the paired phone's name or `Not paired`; the root is then 256 tall. The page (488): a group with
the paired phone (tile `iphone`, name, `Paired 4 Dec`, "Unpair") and "Pause phone alerts"; "Text
me when an agent" with a switch for "Needs you", "Finishes" and "Hits an error", each with its
moment dot; a group with "Only when I’m away" and "Away after  3 minutes ›"; "Approve from the
phone" with a switch per agent and "Allowed  Edits, reads ›". Pairing (256): the code on a white
144 pt tile at x 20 (a stand-in glyph in the mock-up), "Scan with your phone’s camera", "Then
check that the phone shows this code.", the six digits in two threes, "Cancel" and "The codes
match". Copy and defaults are the phone-relay plan's to settle.

### 8.9 Sessions (`17-sessions`, `18-sessions-gear-hover`)

The gear's disc (section 7). Nothing else from this plan. The renders also show decision 4: a
warm orange tile stands where Claude's icon will be and a pale one where Codex's will be. They
are stand-ins with no logo; the real icons are read at run time and never rendered into the
repository.

## 9. What changes relative to the taste plan

Kept: D2 (source as meta), D3 (sound primary, moment secondary), D4 (no artwork), D5 (a hue-free
switch and no percentage; the switch's look changes, S17), D6 (status line only with something to
say), D7, D8, D9, D10, D12, D13, D14, D15, D16, D17, and all of its copy.

| Taste plan | Now | Why |
|---|---|---|
| Rows on black with a rounded hover pill | Rows in inset groups with hairlines; the highlight fills the row | S1 |
| Header `‹ Sounds` on every route | Back disc and the page's title: "Sounds", "Sound", "Clip" | S4 |
| One "Play sounds" row holding the label, slider and switch | A group of two rows: the switch; the volume between two speaker glyphs | A row with a label, a slider and a switch is not a system row. |
| Play glyph at each row's right end | Play in the mark column while highlighted; a chevron at the right | S8 |
| Row text 12 | 13 | The system's body size. |
| Switch 28 × 16, white track and black knob when on | 32 × 20; graphite track when on, white knob always | Proportion to a 40 pt row; S17. |
| "Songs" and "Playlists" as a text switch in the library | A "Playlists" row that opens a page; "Songs" is the group's header | Two rows of tabs is one too many, and a list that leads to lists is a drill-down. (Lead decision.) |
| An open playlist under a `‹ Playlists` line in the list | The page's title is the playlist's name; Back returns to Playlists | S4 |
| Play and Use under the form, the foot empty (D18) | Play and Use in the foot | S18 |
| Text tabs (D11's missing hairline) | A segmented control | The native control for a few peer views. |
| Field well `fillHover` | `fillRaised` | A well darker than the groups under it reads as a hole. |
| Text edge at x 44 for every list | x 44 where a row has a mark, x 20 where it has none (songs, results) | Inside a group an empty mark column is a dent. |
| Waveform well `fillHover`, time line under it | One group holding both | S1 |
| "Length" / "Fade" labels 11 semibold tertiary | 13 regular primary, in a group | They are form rows now. |
| Buttons from x 20 to 540 | From x 10 to 550, the groups' edges | Buttons align with the surfaces above them. |
| Slider track `fillStrong` | `fillControl` | `#2C2C2E` disappears on `#1C1C1E`. |
| Body 480 | 488 | S6 |
| Notes at x 44 | At x 20, on black | They are not rows. |

## 10. Keyboard

The island is key only after a click or the hot key (unchanged). Then, in settings:

| Key | Does |
|---|---|
| Down, Up | Move the highlight through the page's rows, top to bottom, no wrap. With no highlight, either key takes the first row. Every row of a list is reached, on screen or not, and the list scrolls to show it (below). |
| Return, Enter | Perform the highlighted row: open its page, toggle its switch, choose its sound. On Hooks: as a click on the row's switch; with a confirm line open, "Turn Off". |
| Right | Perform the highlighted row if it has a chevron. |
| Space | On a Sounds slot, play it. On any other row, as Return. |
| Left | Back. With a confirm line open: "Cancel". |
| Esc | Back. With a confirm line open: "Cancel". On the root: return to the sessions. (In the sessions: close the island, as today.) |
| The hot key | Closes the island from any page (unchanged). |
| Digits, Delete | Nothing in settings. |

- While the field has typing focus every key but Esc goes to the field (unchanged); Esc drops the
  focus and keeps the text; the next Esc goes back.
- Rows are the actions that answer `SettingsAction.isRow` (new): menu rows, slot rows, switch
  rows, the two Hooks rows, list rows, action rows ("GitHub", "Quit Bellhop", "Choose a file…",
  "Playlists", "Load more"). The back disc, segments, "Repair", links and the editor's buttons
  are reached by pointer and by accessibility, not by the arrows.
- **Order and scrolling (S19).** The order is the model's: `SettingsModel.keyRows` returns every
  row of the page in layout order, whether or not it is on screen (the list is lazy, so rows off
  screen register no target). When a key moves the highlight the model sets `reveal` to that row
  and the list scrolls by the least distance that puts the whole row inside its visible area
  (`ScrollViewReader`; a row's id is its action; no anchor). A row already in view does not move
  the list. The first row scrolls the list to its top, so a group's header comes with it, and the
  last to its end. The scroll runs over `Motion.rowHover`; under Reduce Motion it jumps. The
  pointer never sets `reveal`: a list does not scroll under a resting pointer. Changing the tab,
  the page or the field's text clears it.
- The keyboard highlight is the hover fill and stays until the pointer moves (unchanged).
- Keyboard performs skip the row click guard (unchanged).

## 11. Accessibility

- Every row is one element. Menu row: label "Sounds", value "On", button; the tile is
  decorative and hidden. Switch row: its label, value "on" or "off", `isToggle`. Slot row: the
  taste plan's label, with a named action "Play". Hooks: the switch is the element, "Claude Code
  hooks", value "on" or "off" and then the status line, `isToggle`; "Repair" is its own button,
  "Repair Codex hooks". The confirm line is three elements in order: the question and its
  consequence as one text, "Cancel", "Turn Off"; when it opens VoiceOver is moved to the text.
- Header: the disc is "Back"; the title has the header trait; the crumb is "Codex, Finished".
  The gear stays "Settings".
- Segments are buttons with the selected trait. The key caps read "Control Option B".
- A dot never carries meaning alone: words follow each one. A tile's colour carries none at all.
- Increase Contrast: the text levels lift as today; `hairline` 20 %; `fillControl` `#48484A`.
- Reduce Motion: section 7.
- Targets: rows are at least 32 pt tall and 540 wide; the disc's target is 28 pt; a Hooks
  switch's is 44 × 32.

## 12. Work packages

Order: **WP1 and WP2 in parallel** (disjoint files), **then WP3**. Each leaves the tree shipping.

**Base for all three:** `main` after both PR #11 (the taste plan's package, built) and PR #15
(provider icons in their real colours) have merged. Neither was on the local `origin/main`
(`f006682`) when this was written. Before starting, on the base:

```sh
rg -n "func sourceDetail" Sources/Bellhop/SettingsModel.swift     # one line: #11 is in
rg -n "grayscale" Sources/Bellhop/Marks.swift                      # no output: #15 is in
```

If either check fails, stop and report; do not build on a feature branch. WP1 adapts #11's merged
`SettingsView.swift` and `ClipEditorView.swift` as it finds them: it restyles what #11 built,
keeps its behaviour and tests, and where the two documents disagree section 9 is the rule.

**Reference, not a base:** `/private/tmp/claude-501/s/244453768034/scratchpad/design-settings/prototype.patch`
(against `origin/main` at `fce093f`). It is static mock-up code (`ProtoAppleSettings.swift`, `PA`,
`Proto`) with literal data; none of it ships. Use it for measurements and drawing only.

### WP1: sound pages in groups (look only)

**Files owned**

- `Sources/Bellhop/Theme.swift` (only: add section 5's new tokens, `fillControl`,
  `fillSwitchOn`, `knob`, `tileSounds`, `tileHooks`, `tileNeutral` and `fillTile`; the Increase
  Contrast values of `fillControl` and `hairline`; the doc comments of `fillRaised` and
  `fillStrong`)
- `Sources/Bellhop/SettingsKit.swift` (new: section 6 and `SettingsGrid`)
- `Sources/Bellhop/SettingsView.swift`, `Sources/Bellhop/ClipEditorView.swift`
- `Sources/Bellhop/SettingsModel.swift` (only `SettingsMetrics` and the demo states)
- `Sources/Bellhop/SettingsTypes.swift` (only `SettingsLayout`: `compact` 216, `full` 488,
  `height` becomes `full`; and `inList` for `.libraryPlaylists`)
- `Sources/Bellhop/Snapshot.swift` (only `writeSettingsShots`, plus a new `settings-kit` sheet)
- `Tests/BellhopTests/SettingsViewTests.swift`, `SettingsModelTests.swift` (metrics and demo
  assertions only), new `SettingsKitTests.swift`
- `docs/screens/settings-*.png` (regenerated)

**Spec:** sections 5, 6, 8.2, 8.3, 8.4 and 9; the header of section 7 with the title "Sounds" on
the main page (Back still closes settings until WP3); S15 for `SettingsIslandFrame`. In the
library the back disc sends the existing `.libraryPlaylists` from an open playlist and
`.librarySongs` from Playlists; no new action. The kit sheet draws one tile of each colour, the
switch on, off and dimmed, and the confirm line.

**Tests.** Positive: the group's fill is `#1C1C1E` from x 10 to 550 on every sound shot; each
slot dot's centre pixel is its moment colour at (28, 120 + 128 × section + 32 × row + 16); a
highlighted slot row shows no hue in its mark column and a lit play glyph there; the selected
segment's fill is `fillControl`; the switch's knob is `#FFFFFF` at the right on a `#8E8E93` track
when on and `#FFFFFF` at the left on a `fillControl` track when off; the library page draws a
"Playlists" row at y 80–112 and a group headed "Songs" under it; Playlists and an open playlist
draw no segmented control, the field at y 8–36 and their title in the header; Back from an open
playlist shows Playlists and from Playlists the songs; the editor's buttons are at y 444–472 in
its normal, long-source and failed-export renders; `SettingsLayout.full == 488`,
`SettingsLayout.compact == 216` and the main page's content is 472 tall; the mark column of a slot
row hits `.playSlot` and the rest `.editSlot`; `fillControl` and `hairline` have their Increase
Contrast values; a white 40 pt square rendered inside `SettingsIslandFrame` under a black glyph
is `#FFFFFF` at its centre (S15). Negative: `hueAppearsOnlyInsideSettingsDots` keeps its counts
(nine on the main page, eight with a row highlighted, one in the picker and editor); a silent
slot's mark column hits `.editSlot`; no separator is drawn under a group's last row (the pixel
row at its bottom edge is the group fill); no row draws a play glyph at its right end; tertiary
text in a highlighted row is drawn at the secondary level; the switch has no hue and no black
pixel in its knob, on or off; the library page registers no `.librarySongs` target (the text
switch is gone); the "Playlists" row is absent while the field holds text and when the library
has no playlists; a "Playlists" row scrolled out of view cannot be clicked. Output paths: main (on, off,
highlighted), each picker tab and its empty, loading, blocked and error states, the library's
songs, Playlists and an open playlist, the editor
(normal, long, loading, error, notice); normal and Increase Contrast; snapshot twin and live
drawing (the native-region tests keep passing: one drag on the main page, one field in the
picker, the editor's strips).

**Acceptance**

```sh
swift build -c release 2>&1 | tee "$SCRATCH/build.log"; ! rg -n "warning:|error:" "$SCRATCH/build.log"
scripts/test.sh
rg -n "Proto\.|PA\.|ProtoApple" Sources Tests                                   # no output
rg -n "Color\(hex:|\.white\.opacity\(|Gradient" Sources/Bellhop -g '!Theme.swift' -g '!Snapshot.swift'   # no output
git diff --stat HEAD -- Sources/Bellhop/SettingsServices.swift Sources/Bellhop/NativeInput.swift Sources/Bellhop/IslandController.swift   # no output
.build/release/Bellhop --snapshot docs/screens
git status --short                                                              # staged, nothing committed
```

**Renders** (open each; compare with section 14's reference of the page): every `settings-*`
shot of the taste plan's list, same names, plus `settings-kit`. Each must show groups from x 10
to 550, content from 20 to 540, colour only in dots (and in the kit sheet's tiles), hairlines
between rows and none under the last, the back disc and title, white switch knobs, a 16 pt foot
under the main page, and the editor's buttons 16 pt above the island's bottom edge.

**Suggested line:** `feat(settings): sound pages in inset groups`.

### WP2: the system-settings model (no views)

**Files owned:** new `Sources/Bellhop/SystemSettings.swift`, new
`Tests/BellhopTests/SystemSettingsTests.swift`. Nothing else.

**Spec.** Pure value types and functions, no I/O:

- `ClaudeHookStatus` (`unknown`, `installed(count:total:)`, `failed`) with
  `init(output:exitCode:)` parsing `Bellhop hooks: n/13 events installed`; anything else is
  `failed`.
- `SystemSettingsState`: Claude status, `CodexHookState`, which agent has a command running and
  which (`installing`, `removing`), sounds on, open at login, open on hover, keep history open,
  version and build.
- `SystemRows`: `hooksSummary(_:)` (8.1's table: text and optional dot), `hookRow(agent:_:)`
  (8.5's table: status text, dot, level, switch on, switch enabled, offers repair),
  `rootRows(_:)` (four rows: title, symbol, which tile, value, dot), `turnOffPrompt(agent:)`
  (8.5's question and consequence), `versionLine(_:)`, the hot key's caps from `HotKey.keyCode`
  and `modifiers`.
- `AboutInfo.repositoryURL`.
- Named demo states (`healthy`, `codexUntrusted`, `claudePartial`, `nothingInstalled`,
  `checking`, `running`, `failed`).

**Tests.** Positive: every row of 8.1's and 8.5's tables, one case each; `13/13` and `9/13`
parse; the caps are `⌃ ⌥ B`; the version line; the prompt's words for each agent; the root's
rows are Sounds, Hooks, General, About with the pink, indigo, neutral and neutral tiles. Negative: empty, garbled and `14/13` output is
`failed`; exit 1 with a parsable count is `installed` with that count, not `failed`;
`trustUnknown` is not a problem on the root but offers Repair on the page; a running command
disables the switch and hides Repair; the summary's first-match order (failed before repair
before not installed); the repository URL is https with host `github.com`; no root row is
titled Phone. Output paths: both
agents by every state.

**Acceptance**

```sh
swift build -c release 2>&1 | tee "$SCRATCH/build.log"; ! rg -n "warning:|error:" "$SCRATCH/build.log"
scripts/test.sh unit
git status --short        # exactly the two new files, staged
```

**Suggested line:** `feat(settings): system settings state and row copy`.

### WP3: the menu (after WP1 and WP2)

**Files owned**

- `Sources/Bellhop/SettingsTypes.swift` (routes, actions, `isRow`, `SettingsLayout.height(for:)`)
- `Sources/Bellhop/SettingsModel.swift` (navigation and `back()`, the new actions and effects,
  `keyRows`, `reveal`, which confirm line is open; not `SettingsMetrics`)
- `Sources/Bellhop/SettingsMenuView.swift` (new: root, Hooks, General, About)
- `Sources/Bellhop/SettingsView.swift` (only the route switch, the header's titles, the page
  transition, and `SettingsList`'s scroll reader and row ids)
- `Sources/Bellhop/IslandView.swift` (only `Metrics.bodySize`, `SettingsGear`, the island's
  shadow), `Motion.swift` (only `pageShift`). Not `Marks.swift`.
- `Sources/Bellhop/IslandController.swift`: the settings effects and keys, the history
  preference, `leaveHeld`, and the one change to hook plumbing (S20): `Hooks.run`'s completion
  and `runHooks` take `(Int32, String)`, and their existing call sites follow. `HotKey.swift`
  (`KeyPolicy`); `Targets.swift` and `InteractionPolicy.swift` only if a settings row needs a
  rule there. Not `CodexHooks.swift`, `SettingsServices.swift` or `Sources/BellhopHook`.
- `Sources/Bellhop/Snapshot.swift` (menu shots; the session shots' gear)
- Tests: `KeyboardTests.swift` (with its `runHooks` stub), `PanelGeometryTests.swift`,
  `SettingsSeamTests.swift`, `SettingsModelTests.swift` (routes, key order),
  `ViewModelTests.swift` (the gear), new `SettingsMenuViewTests.swift`;
  `SettingsServicesTests.swift` only for its `runHooks` stub, if it stops compiling
- `README.md` (the settings paragraph and keys), `docs/screens/*.png` (regenerated)

**Spec:** sections 4, 7, 8.1, 8.5, 8.6, 8.7, 8.9, 10 and 11, S15 for the island. New actions:
`openPage`, `toggleHook(agent)`, `confirmHookOff(agent)`, `cancelHookOff`, `repairHook(agent)`,
`toggleLogin`, `toggleHoverOpen`, `toggleKeepHistory`, `openRepository`, `quit`. New effects
carry them to the controller, which calls the routines the right-click menu calls; one more,
`refreshHookStatus`, is emitted whenever settings become visible. There is no Phone row, route,
action or preference.

**Tests.** Positive: `open` shows `root` and asks for both statuses (the stubbed runner sees
`status`; `codexHooks`, given a hooks file that names the hook, has its stubbed runner asked
for `codex-status` even inside its five-minute refresh interval); the island opening onto a kept settings
page asks again; entering Hooks asks for nothing; a `status` answer of `9/13` puts "Claude Code
needs repair" on the root with the Hooks page never opened; each root row opens its page; Back
from each page is its parent and from `root` closes settings; Back from an open playlist is
Playlists, then the songs, then Sounds; `height(for:)` is 216 or 488 by route and no route is
shorter than its parent; `bodySize` follows the route; Down, Up, Return, Right, Left, Space and
Esc each do section 10's thing on the root, on Sounds and in the picker; Esc in a focused field
only drops the focus; with 40 rows in the picker `keyRows` returns all 40 whatever the visible
region, Down thirty times highlights the thirtieth and sets `reveal` to it, and in the hosted
live view that row's registered rect then lies inside `listRegion`; a click on a hook switch that
is off runs `install` and the row reads `Installing…` until the stub returns; a click on one that
is on runs nothing and opens the confirm line with 8.5's words; "Turn Off", by click and by
Return, runs `uninstall`; Repair runs the install; a non-zero exit from `install` shows the
failed row; the three General switches flip their preference; Keep history open makes a freshly
opened island start with history open; `openRepository` opens the constant; the gear's disc is
`fillRaised` from x 516 to 540; the healthy root render has exactly two coloured regions,
`tileSounds` at (22, 28) and `tileHooks` at (22, 84), each equal to its token, and with a Codex
problem a third, dot-sized, beside the Hooks value; after a keyboard Back from Sounds with the
pointer at y 400 of the body no collapse is scheduled, further samples outside schedule none, and
one sample inside followed by one outside schedules it after `Motion.collapseExpanded`.

Negative: a click on a Hooks row away from its switch does nothing and the pointer over the row
sets no highlight; "Cancel", Esc, Left, a second click on the switch, moving the highlight and
Back each close the confirm line with no command run; switching on opens no confirm line; opening
Codex's line closes Claude's; the pointer over a list row never sets `reveal`; Up on the first
row and Down on the last neither move nor wrap; changing the tab clears `reveal`; while
`leaveHeld` is set a click outside and the hot key still close the island; a route change that
keeps or grows the height does not set it; a pointer Back, with the pointer on the disc, leaves
it clear and the next leave closes as today; it does not survive a collapse; the keys do nothing
in settings while the panel is not key; a hover-opened island that never took key ignores arrows;
digits and Delete do nothing in settings; Left on the root closes settings and never the island;
the back disc, segments and "Repair" are not in `keyRows`; `SettingsServices.open` still refuses
`https://github.com/…` (the allow-list is unchanged); the General and About renders have no hue
at all; neither coloured tile token equals a state colour; with a stubbed icon lookup that
returns a coloured image, the Hooks rows draw it unchanged (chroma above 24 at the tile's centre)
and every other coloured pixel on the page is in a dot; with nothing installed the Hooks page has
no hue and shows two glyph tiles on `fillTile`; quitting is only reachable from About and the
right-click menu. Output paths: every route and the picker's three library states; both sizes and
the transitions between them; pointer and keyboard; each hook state from WP2's demo states and
the confirm line for each agent; normal, Increase Contrast and Reduce Motion (the transition has
no offset, the reveal does not animate).

**Acceptance**

```sh
swift build -c release 2>&1 | tee "$SCRATCH/build.log"; ! rg -n "warning:|error:" "$SCRATCH/build.log"
scripts/test.sh
rg -n "Proto\.|PA\.|ProtoApple" Sources Tests                                   # no output
rg -n "Color\(hex:|\.white\.opacity\(|Gradient" Sources/Bellhop -g '!Theme.swift' -g '!Snapshot.swift'   # no output
git diff --stat HEAD -- Sources/Bellhop/SettingsServices.swift Sources/Bellhop/CodexHooks.swift Sources/BellhopHook   # no output
.build/release/Bellhop --snapshot docs/screens
git status --short
```

Never run the binary with any argument other than `--snapshot <dir>`; anything else launches the
app. Do not pass `--local-icons`. Logs go to the scratchpad.

**Renders**

| Shot | Must show |
|---|---|
| `settings-root`, `-hover`, `-hooks-problem` | Four rows in three groups, 216 tall, a 16 pt foot; a pink Sounds tile, an indigo Hooks tile, grey General and About tiles; no Phone row; one amber dot and "Codex needs repair" in the third. |
| `settings-hooks`, `-problem`, `-confirm`, `-checking`, `-running` | Two 48 pt rows; glyph tiles on `fillTile` (snapshots read no installed icon); white knobs on a graphite or a dark track; a dot only beside a problem; "Repair" only then; in `-confirm` the line under Claude Code with its switch still on. |
| `settings-general` | Three switches; three key caps; one footer line. |
| `settings-about` | The stand-in tile, the version, two groups; "Quit Bellhop" last, white. |
| `3-expanded` and the other session shots | The gear in a disc ending at x 540; nothing else moved. |
| every settings shot | The back disc at x 20 to 44, the title at x 56, groups x 10 to 550, no colour outside dots and the root's two tiles. |

**Suggested line:** `feat(settings): a settings menu with Sounds, Hooks, General and About`.

## 13. Risks

- **R1. The base is two merges away.** PR #11 and PR #15 were not on the local `origin/main`
  when this was written. WP1 restyles files #11 changes; it must start from the merged result
  (section 12's two checks), and where the two disagree, section 9 is the rule.
- **R2. Mock-ups are static.** They are drawn from literal data on `origin/main` at `fce093f`,
  not on #11's code or the real model. My files, Search, an open playlist, the blocked, loading
  and error states, the long-source editor and the hook states other than healthy, untrusted,
  not installed and the confirm line are specified by rule and not rendered. WP1's and WP3's
  renders are the first.
- **R3. Two sizes, and a held leave rule.** The island resizes between the root and Sounds, and
  when settings close. While the rule is held (S6) an island can stay open with the pointer away
  from it until a click outside, Esc or the hot key. That is the lead's decision; check on device
  that it never feels stuck, and that the spring and the page shift read as one motion.
- **R4. Esc no longer closes settings in one press** (S13). Tests that pin "Esc closes" in
  settings change in WP3. If the owner wants the old key back, it is one line in `handle(_:)`.
- **R5. A switch that edits `~/.claude/settings.json`.** Off now asks first and the row is not a
  target (S9). On is still one click, on a 44 × 32 target; it is the same command as the menu
  item and the installer writes a backup.
- **R6. The gear's disc** adds a grey shape to a header that was text only, and moves the glyph
  6 pt left. Rendered both ways (`variants/G`); cheap to revert.
- **R7. Keyboard order has a second source.** For scrolling (S19) the key order comes from the
  model, not from the targets' geometry as in the session list; the two must agree for rows on
  screen, and a test pins that. Segments, "Repair" and the editor's buttons are still out of the
  arrows' reach.
- **R8. Contrast in groups.** Secondary text is 6.8:1 on the group fill (7.4:1 on black), under
  the quiet plan's 7:1 test floor for black. The floor in tests stays for black; the group values
  in section 5 are asserted separately at 4.5:1. White glyphs on the pink and grey tiles are
  3.6:1 and 3.3:1, above the 3:1 floor for glyphs and below the text floor; they are Apple's own
  pairings.
- **R9. Tile colours.** The owner chose colour (decision 5) over the architect's and the review's
  neutral tiles (`variants/A`). Two things to look at on device: the pink Sounds tile shares the
  root with a red dot when a hook has failed, and Hooks is indigo where Apple would use blue
  (`variants/B`). Either tile is one constant.
- **R10. Phone is specified, not built** (8.8). Its copy is provisional, and when its row
  returns the root grows to 256 and Hooks, General and About with it.
- **R11. Provider icons are stand-ins in every render.** The amber needs-you dot on a warm
  orange icon is separated only by its 2 pt black ring (`17-sessions`, first row); the quiet
  plan's A3 argued against exactly this and the owner has overruled it. Judge it on device with
  the real icons. A pale icon puts the ring on white (quiet R6).
- **R12. `HarnessIcon` changes in PR #15.** WP3 uses it as it finds it on the merged base and
  adds no parameter to it.
- **R13. The review's ninth finding is kept as designed** (lead decision); the owner checks it
  on device before the menu ships. Its text was not passed to the architect, so it is not
  restated here.
- **R14. The editor's buttons are 16 pt from the island's bottom edge** (S18), the edge a pointer
  slips over. The hit region's tolerance and the leave delay cover a slip; check on device.
  Putting them back under the form is one layout change (`variants/K`).
- **R15. The graphite switch is quiet.** On and off differ by position and by 3.5:1 of tone, with
  no hue. If the owner reads the on state as "disabled", the fix is the track's value, not a
  colour.

- **R-F4 (later package):** Codex `codex-status` exits 1 for a partial install ("k/8 events installed"), which `CodexHookState` maps to Not installed with no Repair, unlike a partial Claude install. Fixing it needs CodexHooks.swift, which WP2 must not touch.

## 14. Evidence

Under `/private/tmp/claude-501/s/244453768034/scratchpad/design-settings/` (not durable):

- `final/`: `01-settings`, `02-settings-hover`, `03-settings-hooks-need-repair`, `04-sounds`,
  `05-sounds-hover`, `06-sounds-off-back-hover`, `07-sound-picker`, `08-sound-picker-library`,
  `09-sound-picker-playlists`, `10-clip-editor`, `11-hooks`, `12-hooks-need-repair`,
  `13-hooks-turn-off-confirm`, `14-hooks-nothing-installed-fallback-glyphs`, `15-general`,
  `16-about`, `17-sessions`, `18-sessions-gear-hover` (all `.png`).
- `variants/`: `A-grouped-neutral-tiles`, `A-grouped-neutral-tiles-hooks-need-repair`,
  `B-colour-tiles-hooks-link-blue`, `C-sidebar`, `D-flat-no-groups`,
  `E-root-at-one-fixed-height`, `F-sounds-trailing-values`, `G-sessions-plain-gear`,
  `H-sessions-grouped`, `I-sessions-fallback-glyphs-no-icons-installed`,
  `J-neutral-tiles-3A3A3C`, `K-clip-editor-buttons-under-form`, `future-phone`,
  `future-phone-pair`.
- `prototype.patch`: the mock-up code.
- `tools/check.swift`: measures hue clusters, lit content and the group fill's edges. On the
  final renders: groups run x 10 to 550 on every page; lit content x 20 to 540 (the editor's
  waveform and buttons to the group edges); the compact pages are 216 tall and the full ones 488.
  Coloured regions: two on the root (the Sounds and Hooks tiles), three with a hook problem (the
  dot); none on General; nine dots on Sounds (eight with a row highlighted); one dot in the
  picker, Playlists and the editor; on Hooks the Claude stand-in, plus one dot with a problem,
  and nothing at all with no icon installed; the app icon on About; the four Claude stand-ins
  and the state dots in the session list.
- Not run: the test suite against the prototype. The prototype adds views and four small edits;
  it changes no shipped behaviour and is not meant to pass review.
