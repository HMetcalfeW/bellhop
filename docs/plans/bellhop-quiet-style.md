# Bellhop: the quiet style

One Sonnet builder, one work package. The playbook (`~/.claude/skills/playbook/SKILL.md`) binds
the builder: stage only, never commit, tests for the positive and the negative case, no files
outside the package.

This plan replaces the "option C" look (emoji tiles on state gradients, horizon, row washes,
textures, shimmer). It changes how the island is drawn, not what it says or how it behaves.

## 0. Decisions on record

Owner decisions (final, verbatim where quoted):

1. "I don't like the color scheme too much right now; it looks too AI."
2. "The emojis are goofy; I hate them; show the agent harness icon rather than an emoji."
   No emoji anywhere. The row's leading mark is the harness's own app icon, read at runtime.
   Committed screenshots use a neutral monochrome glyph per harness; no third-party logo enters
   the repo. The agent badge is dropped. State is carried by a small dot or label.
3. The accepted meaning of the hues stays: amber needs you, green your turn, blue working, red
   error, graphite ready.
4. Standing: every row shows `harness · model` text; a title is never cut off by its meta; the
   closed island is pure black with no rim; subagent counts are shown.

Lead constraints: native and restrained like Apple's Dynamic Island and macOS system UI. Flat
pure-black surface; no gradients, washes, glows, shimmer or textures; SF Pro and SF Mono; system
colours at small sizes only; one hover treatment and one selection treatment; minimal motion that
respects Reduce Motion. The in-island settings page (branch `feat/settings-views`) gets the same
tokens.

Architect decisions (each `architect decided`, reason given; none needs Hunter):

| # | Decision | Why |
|---|---|---|
| A1 | **Hue appears only in state dots and in installed provider icons**, plus the one count beside the collapsed dot. No tinted text, tile, row, link or button anywhere else. Fallback glyphs stay monochrome. *2026-12-06 owner decision: provider icons in full colour.* Supersedes the original "only inside state dots". | It is the whole direction in one checkable rule, and a pixel test can hold it (section 6). Measured on the final renders: every coloured pixel in the open island lies inside a dot. |
| A2 | In a live row the dot sits on the harness icon's bottom-trailing corner (8 pt, 2 pt black ring). The state label on the right stays, in neutral grey. | Tried five placements (section 8). The corner dot keeps colour at the left edge where the eye scans, needs no layout change, and is the system's own idiom (a status dot on an icon). A dot beside the right-hand label does not fit `permission` in the 64 pt column; a leading gutter dot costs 12 pt of title width. |
| A3 | ~~Installed app icons are drawn desaturated (`.grayscale(1)`).~~ **Superseded 2026-12-06 (owner decision: provider icons in full colour):** installed icons are drawn in their own colours, with no grading, tint or added dimming. | The owner: "The Claude code icon is gray and not orange; we should use the actual provider ICON." The original reasoning (terracotta sits a few steps from the needs-you amber) is accepted as a cost; the state dot keeps its black ring on the icon's corner. See risk R1. |
| A4 | The icon lookup no longer falls back to the **host** app. Order: the agent's app(s), then its editor extension, then the fallback glyph. | The mark now means "harness". A Terminal or iTerm icon on a Claude row would mislabel it and make Claude and Codex rows identical. |
| A5 | Fallback glyphs: Claude `asterisk`, Codex `chevron.left.forwardslash.chevron.right`, anything else `terminal`. `sparkle` is removed. | The sparkle is the stock "AI" mark the owner is reacting to. |
| A6 | State hues are Apple's dark system colours, except green: `#3CE480` instead of systemGreen `#30D158`. | systemGreen against systemRed is ΔE 14.7 under deuteranopia; the existing test floor is 25. `#3CE480` is the nearest green (ΔE 13 from systemGreen) that clears it (27.1). The other four are exact. |
| A7 | Error text on a row is `text.primary`, not red. | Rule A1; the red dot, the `error` label and the "Needs you" section already say it. |
| A8 | Elapsed times and ages are SF Pro with tabular digits, not SF Mono. Mono is for machine strings only (files, commands, the word `claude`). | Apple sets times in the UI face; mono times read as a dev tool. |
| A9 | Layout metrics do not change: every `Metrics` constant keeps its value. | The hit-testing, freeze and title-fit rules and their tests depend on them; nothing in the look needs them moved. |
| A10 | One hover fill, white 6 %, for rows, buttons, tabs and the gear; a control inside a hovered row stacks the same fill on top. Keyboard highlight is the same fill. One selection mark: a `✓` in `text.primary`. | "One hover, one selection." |
| A11 | Motion: only the collapsed needs-you or error dot pulses. Everything decorative is deleted, not disabled. | "Minimal and purposeful." The closed island is the one place a moving dot is the only signal. |
| A12 | History rows get the harness icon at 16 pt, dimmed. | It keeps titles aligned with live rows and tells Claude from Codex without reading the meta. |
| A13 | The package applies to whatever the base contains. Sections that name files absent from the base (`SettingsView.swift`, `ClipEditorView.swift`, the hygiene PR's footer and remove views) are skipped and listed under DEVIATIONS. | Three PRs are in flight; the tokens and the island restyle do not depend on the other two. See risk R2. |

## 1. Goal

The island looks like part of macOS: a flat black panel, white text in four levels, the harness
icon on each row, and one small coloured dot per row that says its state.

## 2. Non-goals

- Any change to what rows say, their order, sections, sizes, hit targets, timings of open, close
  or peek, sounds, hooks, or the settings page's behaviour.
- A light appearance. The island is black in both system appearances.
- Building the "History · N" footer or the row remove button. Another PR builds them; this plan
  fixes their look (5.9, 5.10).
- New settings, flags or a way to switch styles. The old look is deleted.

## 3. Tokens

All values live in `Theme.swift`. No other file except `Snapshot.swift` contains a hex literal or
a `.white.opacity(` literal (gate G4).

### 3.1 Colour (dark values; the island has no light variant)

| Token | Value | Use |
|---|---|---|
| `surface` | `#000000` | Every island surface in every mode. |
| `state.needsYou` | `#FF9F0A` | systemOrange. Dot only. |
| `state.yourTurn` | `#3CE480` | systemGreen moved for colour-blind separation (A6). Dot only. |
| `state.working` | `#0A84FF` | systemBlue. Dot only. |
| `state.error` | `#FF453A` | systemRed. Dot only. |
| `state.ready` | `#8E8E93` | systemGray. Dot only. |
| `text.primary` | white 92 % (`#EBEBEB`, 17.6:1) | Titles, the question, header counts, selected items. |
| `text.secondary` | white 60 % (`#999999`, 7.4:1) | Activity line, state label, history titles, option hints. |
| `text.tertiary` | white 46 % (`#757575`, 4.6:1) | Meta, times, section headers, glyphs at rest. |
| `text.quaternary` | white 28 % (`#474747`, 2.3:1) | Never text. The peek fuse; waveform bars outside the clip window. |
| `fill.hover` | white 6 % (`#0F0F0F`) | Hover, keyboard highlight, text field and waveform wells. |
| `fill.raised` | `#1C1C1E` | Fallback icon tile; secondary button. |
| `fill.strong` | `#2C2C2E` | Slider track; the "On" capsule. |
| `hairline` | white 10 %, 0.5 pt | Under the settings tab row only. |
| `shadow` | black 55 %, radius 22, y 10 | Open modes only, as today. None when collapsed. |

Increase Contrast lifts each text level one step: primary 100 %, secondary 75 %, tertiary 60 %,
quaternary 46 %. Implement the four levels as one `ShapeStyle` type that resolves from
`EnvironmentValues.colorSchemeContrast` (`resolve(in:)`, macOS 14; compiled in the prototype), so
views stop reading the contrast themselves. Where a `Color` or `CGColor` is needed (Canvas, the
fuse's Core Animation layer), the type exposes its two values and the caller picks by contrast.

Pairwise separation of the five state colours, computed with `ColorMath`: normal vision ΔE ≥ 52.8;
deuteranopia ΔE ≥ 25.6 (needs you vs error); contrast on black ≥ 5.76:1.

### 3.2 Type

| Role | Font | Level |
|---|---|---|
| Row title | SF Pro 13 semibold | primary; `New session` secondary |
| Header left, header count, peek word | SF Pro 12 semibold | primary |
| Activity line; question text | SF Pro 12 regular | secondary; the question, and an error message, primary; "Waiting for your first prompt" tertiary |
| Machine strings | SF Mono 11 (10.5 in the child line, permission detail and hooks line) | secondary |
| Meta `harness · model · folder · branch` | SF Pro 11 regular | tertiary |
| State label (`question`, `your turn`, …) | SF Pro 11 medium | secondary |
| Elapsed and ages | SF Pro 11 regular, tabular digits (10.5 in the child line) | tertiary |
| Section header; its count | SF Pro 11 semibold; 11 regular tabular | tertiary |
| History title | SF Pro 12 regular | secondary |
| Collapsed count | SF Pro 12 semibold tabular | the state's colour |

### 3.3 Spacing, sizes, radii

Unchanged from `Metrics` and `Motion`: expanded 560, peek 480, wing 44, list inset 10, row inset
10, mark column 32, mark-to-text gap 12, state column 64, rows 58 / 80 / 78 (+14 with meta below),
history row 30, section header 26, section gap 6, footer 18, island radius 22 open and 9
collapsed, ears 12 and 6.

New or changed:

| Thing | Value |
|---|---|
| Harness icon | 32 pt live, 16 pt history. Tile radius = size × 0.25, continuous. |
| Fallback glyph | SF Symbol at size × 0.44, medium, `text.primary`. |
| State dot | 5 pt left wing; 6 pt right wing, header, settings; 8 pt on the icon inside a 12 pt black disc, offset (3, 3) from the icon's bottom-trailing corner, so its centre is 3 pt inside the corner. |
| Hover fill radius | 10 for rows and the footer; 8 for controls up to 28 pt tall; a circle for the remove and play glyphs. |
| Buttons | 28 pt tall, radius 8. |

## 4. What is deleted

`Theme.swift`: `Texture`, `Swatch`, the five palettes, `sky/amber/mint/red/graphiteTint` and their
hex names, `Phase.swatch`, the `Swatch` extension, `TextureRenderer`, `Noise`. Kept: `Color(hex:)`,
`ColorMath`, `Phase.tint`, `Phase.tintHex`, `Phase.legend`, `Theme.mono`.

`Marks.swift`: `TaskEmoji`, `EmojiPins`, `AgentSession.emoji`, `HistoryEntry.emoji`,
`SurfaceModel`, `Metrics.dominant`, `TaskMark`, `MarkBackdrop`, `AgentGlyph`, `PanelSurface`,
`HorizonLayer`, `GrainLayer`, `TextureFloor`, `RowWash`, `AgentIcon.host(env:)`, the `.app(host)`
source, and the `env`/`host` parameters of `AgentIcon.order`, `AgentIcon.resolve`,
`AgentIcons.found` and `AgentIcons.resolveNow` (the cache keys by agent alone). Kept: the app and
extension lookup, `AgentIcons.enabled`, `fallbackSymbol` (new values, A5).

`Motion.swift`: `breathePhase`, `horizonCrossfade`, `canvasInterval`, `digitsInterval`,
`shimmerPeriod`, `shimmerBand`, `shimmerSweep`, `shimmerAlpha`, `pulseRingScale`,
`pulseRingOpacity`, `ShimmerLayer`, `SignalDot`'s ring layer and `ring` parameter. `FuseLayer`
takes one `hex` and draws a plain `CALayer` (no gradient). Kept: `breatheLow` 0.5, `breatheHigh`
1.0, `breathePeriod` 1.6 (they now time the one pulse), every other constant.

`IslandView.swift`: `surface(_:_:_:animate:)`, `GradientWord`, `HistoryRow.separator` and the
hairline over "Show more", `MetaText.opacity`, `Elapsed.opacity`, every
`@Environment(\.colorSchemeContrast)` that the text levels make unused.

`RowText.swift`: `metaOpacity(hot:increasedContrast:)` (hover no longer changes the meta).

## 5. Components

### 5.1 Collapsed island

Pure black, no rim, no shadow, drawn 1 pt wider than the notch as today (`Motion.notchBleed`); the
hover acknowledgement (wider shape, content 80 % to 100 %) is unchanged. Left wing: up to four flat
5 pt dots, 4 pt apart, 14 pt from the edge, in the rows' state colours. Right wing: one flat 6 pt
dot, 5 pt gap, the count in the same colour. No ring. When the count is needs-you or error the dot
alone pulses (5.12). The quiet rule (no wings) is unchanged.

### 5.2 Header (expanded)

Left: `5 sessions · 2 agents`, primary. Right: a 6 pt state dot, 6 pt gap, `1 needs you` or
`1 working` in primary, then 8 pt, then the gear. The count's wording and priority are unchanged.

### 5.3 Gear

`gearshape` 13 pt, tertiary; hovered: primary over a 24 × 24 hover fill, radius 8. The 28 pt hit
target and its position are unchanged.

### 5.4 Peek

Band: the state word (`Question`, `2 need you`) in primary with **no dot**; elapsed time at the
right in tertiary. Below it the one live row as in 5.5 without the state column; its icon carries
the dot. Fuse: 2 pt capsule, flat `text.quaternary` (`#474747`; `#757575` under Increase
Contrast), same insets, timing and pause rule as today.

### 5.5 Live row

`[icon 32][12][title · meta / activity / third line][12][state column 64]`, heights as today.

- Mark: `HarnessIcon` (5.7) with the state dot on its corner.
- Title, meta, placement (inline or below) and truncation: unchanged rules; colours from 3.2.
- Activity: the verb (`Editing`) and the text are both secondary; the mono face alone separates
  the file name. No tint.
- Option hints and permission detail: secondary.
- State column: line 1 the state label, secondary; line 2 the elapsed time, tertiary. Hovered:
  line 2 becomes `Jump ↗` in secondary (and the remove glyph, 5.10).
- Hover: fill 5.11 behind the whole row, inset 1.5 pt top and bottom. Nothing else changes on
  hover.

### 5.6 Subagent child line

Unchanged content and caps (three items, then `+n`; subagent totals stay in the header and in the
"Waiting on n agents" verb). Icon `arrow.triangle.branch` or `apple.terminal`, 9 pt medium,
tertiary (no blue). Label secondary: SF Pro 11 for an agent, SF Mono 10.5 for a shell. Age SF Pro
10.5 tabular, tertiary. `+n` tertiary.

### 5.7 Harness icon (replaces the emoji tile and the badge)

One view, `HarnessIcon(agent:size:)`, used by live rows (32), history rows (16) and settings if it
ever needs one.

- Installed app icon: drawn at size × 1.12 (the existing margin compensation), in full colour.
- Installed extension icon: drawn at size, clipped to radius size × 0.25, in full colour.
- Nothing installed, icons disabled (snapshots), or still resolving: `fill.raised` tile with the
  fallback glyph (A5) in `text.primary`.
- No stroke, no shadow, no gradient, no badge.

### 5.8 History rows

`[icon 16, centred in the 32 pt column, opacity 0.7][12][title][≥8][meta]`, 30 pt. Title
secondary; meta tertiary; the meta-fitting rule is unchanged. No separators. Hovered: fill 5.11;
the meta is replaced by `Resume` in secondary (and the remove glyph). The icon does not change on
hover. Until the hygiene PR lands, the "Recent n" header follows the section header spec and
"Show more" is SF Pro 11 regular tertiary at the text inset, secondary plus the fill when hovered.

### 5.9 "History · N" footer button (built by the hygiene PR; look only)

A 30 pt row with 10 pt side padding, so its label starts where section headers start. Label
`History · 5`: SF Pro 11 semibold, tabular digits, tertiary. Trailing `chevron.right` 9 pt
semibold, tertiary, turned 90° when the history is open (`Motion.rowHover`). Hovered or
keyboard-highlighted: label secondary, fill 5.11 across the row, radius 10. No hairline above it;
the 6 pt section gap separates it. Rendered closed in `3-expanded.png` and open in
`4-history-open.png` from a prototype mock.

### 5.10 Row remove button (built by the hygiene PR; look only)

`xmark` 8 pt bold in an 18 pt circle, visible only while its row is hovered or highlighted. At
rest: secondary, no fill. Pointer on it: primary, with a `fill.hover` circle stacked on the row's
fill. Never red. Live row: at the trailing end of the state column's second line, 4 pt after
`Jump ↗` (together 62 pt; they fit the 64 pt column). History row: 4 pt after `Resume`.
Accessibility label "Remove". Rendered in `3-expanded-hover.png` and `4-history-open.png`.

### 5.11 Hover, highlight, selection

`HoverFill(hot:radius:)`: a continuous rounded rectangle of `fill.hover`, shown or hidden over
`Motion.rowHover` (0.12 s). It is the only hover and keyboard-highlight treatment. A text control
additionally steps one text level up (tertiary to secondary, secondary to primary). A control
inside a hovered row stacks its own `HoverFill`. Selection is a 10 pt bold `checkmark` in primary
before the item; the item's text does not change colour.

### 5.12 Motion

| Kept | Deleted |
|---|---|
| Open and close springs, content in and out, row stagger, reorder, hover fade, child-line fade, the peek fuse. | Breathing working dots, the pulse ring, the row shimmer, moving hatching and digits, the horizon crossfade. |

The one pulse: the collapsed right-wing dot, only when the count is needs-you or error. Opacity
1.0 to 0.5 and back, 1.6 s per cycle, ease in-out, a `CABasicAnimation` on the existing
`SignalDot` layer. Static at full opacity under Reduce Motion, when the window is occluded, and in
snapshots (`bellhopAnimate` false). No dot in the open island moves.

### 5.13 Empty states

"Nothing running. Start `claude` in a terminal…" secondary. `hooks: not installed ·` tertiary
mono; `Install` primary, underlined when hovered (it is the one text link in the island; no hue).

### 5.14 Settings page (`SettingsView.swift`, `ClipEditorView.swift`; look only)

Flat black; the three moments keep a 6 pt dot in the state colours; everything else is neutral.
Not rendered by this plan (the files are on another branch); the builder verifies with the five
settings shots.

`SettingsView.swift`:

1. `SettingsIslandFrame`: the `PanelSurface(...)` background becomes `Color.black`.
2. `SettingsTint`: delete `cream` and `coral`. `moment(_:)` returns needs you `state.needsYou`,
   finished `state.yourTurn`, error `state.error`, and is used by the slot dot only.
3. `SlotRowView`: dot 7 pt to 6 pt. Moment name primary, sound secondary, source tag tertiary; a
   missing file's tag is primary, not amber. Play glyph tertiary; pointer on it: primary over a
   stacked 22 pt circular fill.
4. `SettingsRowFill`: deleted; every use becomes `HoverFill(hot:)` (0.07 becomes 0.06).
5. `SettingsHeader`: back chevron and "Sounds" secondary, primary plus a radius-8 fill when
   hovered; the crumb at the right secondary.
6. `SettingsSectionHeader`, `SettingsNote`, tags, counts, artists, placeholders: tertiary.
   `SettingsStatusLine`: tertiary, or primary when it is an error (no coral, no red).
7. `PlaySoundsRow`: title primary. Capsule on: `fill.strong`, "On" primary; off: `fill.hover`,
   "Off" tertiary; hovered: a stacked fill. Speaker glyph and percentage tertiary.
8. `StripTrack` and `SettingsDragStrip`: remove the `tint` parameter. Track `fill.strong`, filled
   part `text.secondary`, knob white.
9. `PickerTabsRow`: selected tab primary, others tertiary, hovered secondary over a radius-8 fill.
   The hairline under the row stays (`hairline`).
10. `FilterFieldRow`: well `fill.hover`, radius 8; glyph and placeholder tertiary; typed text
    primary; "Search" follows `LinkLabel`.
11. `CheckSlot`: remove `tint`; the check is primary. `ChoiceRow`, `SavedClipRow`: the label is
    primary whether selected or not; secondary text tertiary.
12. `LinkLabel` ("Clip...", "Listen on Apple Music", library actions, "Load more"): remove the
    mint default and the `tint` parameter. Secondary; hovered: primary over a stacked radius-6
    fill, no underline. "Delete" is the same link; it is not red.
13. `LibrarySwitchRow`: selected primary, hovered secondary, rest tertiary. Song, playlist and
    result rows: title primary, artist tertiary, tag tertiary.
14. Durations (`0:03`, clip lengths): SF Pro tabular, not mono.

`ClipEditorView.swift`:

1. Drop every `SettingsTint.moment(...)` use; nothing in the editor is tinted.
2. `WaveformView`: well `fill.hover`, radius 10. Bars inside the window `text.primary`, outside
   `text.quaternary`. Window fill white 10 %. Handles 2 pt, `text.primary`. "Reading..." tertiary.
3. `OverviewStrip`: window `fill.strong`; bars tertiary.
4. Time read-out and the `StripRow` values: SF Pro 11 tabular, secondary. `StripRow` labels
   tertiary.
5. `ClipTitleLine`: title primary, tag tertiary, the store link as `LinkLabel`.
6. `ClipErrorBox`: primary.
7. `ClipButtons`: "Play" `fill.raised`, label primary, radius 8, a stacked fill when hovered.
   "Use for …" is the page's one primary button: fill `text.primary`, label black, radius 8;
   hovered: fill white 100 %.

If `NativeInput.swift` sets text or placeholder colours for the live field, they become primary
and tertiary.

## 6. Work package WP1: quiet style

**Dependencies:** none. Start from the branch's committed state; the prototype edits left in
`/Users/hunter/Projects/bellhop-worktrees/design-quiet` (Theme, Marks, IslandView) are a
reference, not a base. They contain `Proto` switches, mocks and stubs that must not ship (gate G3).

**Files owned**

- `Sources/Bellhop/Theme.swift`, `Marks.swift`, `Motion.swift`, `IslandView.swift`,
  `RowText.swift` (only `metaOpacity`), `Snapshot.swift` (only `MarkSheet`, `StateLegend`, and
  icon calls)
- `Tests/BellhopTests/MarkTests.swift`, `NotchBlendTests.swift`, `ViewModelTests.swift`,
  `InteractionPolicyTests.swift`
- `README.md` (the state table, the row description, the icon and accessibility paragraphs, the
  file map), `docs/screens/*.png` (regenerated)
- If present in the base: `Sources/Bellhop/SettingsView.swift`, `ClipEditorView.swift`,
  `Tests/BellhopTests/SettingsViewTests.swift`, and the hygiene PR's footer and remove views

**Spec:** sections 3, 4 and 5. In addition:

- `Snapshot.MarkSheet` becomes a grid of harness (claude, codex, other) by state (five columns):
  the 32 pt mark with its dot, the state name under it in secondary; a last line with the three
  16 pt history icons. `StateLegend` keeps its two rows (normal, deuteranopia): mark with dot,
  6 pt dot, state name in secondary, hex in tertiary, and the 5 pt wing dots. Snapshots keep
  `AgentIcons.enabled = false` unless `--local-icons` is given.
- README: describe the look in two or three sentences; the state table loses its Texture column.

**Tests** (Swift Testing, in the files above)

Positive:

- The five state hexes are the table's; all are distinct.
- Each text level's contrast on black: primary and secondary ≥ 7:1, tertiary ≥ 4.5:1; under
  Increase Contrast every level is brighter than its normal value and tertiary reaches 7:1.
- Colour-blind and contrast tests stay with their thresholds (deuteranopia ΔE ≥ 25, normal ≥ 30,
  4.5:1 on black).
- `aLiveRowDrawsItsStateDotOnTheIconCorner` (every phase): render the expanded island with one
  session; the pixel at the dot's centre (body left + 20 + 32 − 3, icon top + 32 − 3) is the
  phase's colour within 2 per channel.
- `theOpenSurfaceIsFlatBlack` (every phase × peek, expanded): the strip from 2 pt to 8 pt inside
  the body's left edge, from the notch's bottom to 22 pt above the island's bottom, is opaque
  `#000000`; for expanded also the footer, from 17 pt to 1 pt above the bottom edge, between the
  corner radii.
- Icon lookup: Claude tries its app then its extension; Codex both apps then its extension; the
  first hit wins; fallback symbols are `asterisk`, `chevron.left.forwardslash.chevron.right`,
  `terminal`.
- The pulse: a `SignalDot` view configured to pulse and animate has the opacity animation.
- The fuse test keeps its assertions with the one-colour `FuseLayer`.
- All existing `NotchBlendTests` except the floor-texture one pass unchanged.

Negative:

- `hueAppearsOnlyInsideStateDots` (expanded with all five phases; peek; fallback glyphs, no icon installed), and `hueAppearsOnlyInsideStateDotsAndInstalledIconTiles` (an orange stand-in injected: colour is also allowed inside each icon's tile, nowhere else): every pixel inside the
  island body with chroma (max − min channel) above 24 lies within 5 pt of a dot centre. The
  prototype measures exactly this: clusters only at the header dot and at x = 49 pt on each row.
- `systemGreenWouldNotSeparateFromRed`: ΔE under deuteranopia between `30D158` and `FF453A` is
  below 25, which is why the green is moved.
- A history row has no state colour anywhere in its 30 pt.
- The host app is never asked for an icon (the stub lookup records no `app:<host>`), and with
  nothing installed the result is nil.
- No animation is added to a dot that does not pulse, nor to a pulsing one when animation is off
  (Reduce Motion).
- The collapsed island has no ring: the existing rim and shadow tests cover it and must still pass.
- Removed with their subjects: the nine emoji tests, the swatch, horizon, wash and floor tests,
  `theDominantStateFollowsTheRightWingPriority`, the `metaOpacity` test, the host test, the
  deleted `Motion` constants' assertions.

Output paths, each covered: collapsed, peek and expanded; the five phases; fallback glyph versus
installed icon (stubbed lookup); normal versus Increase Contrast (token test); animated versus
Reduce Motion (layer test); snapshot twins versus Core Animation layers (dot and fuse). If the
settings files are present: `theSettingsSurfaceIsFlatBlack` and the existing five render tests.

**Acceptance commands** (run in the builder's worktree root)

```sh
swift build -c release 2>&1 | tee build.log; ! rg -n "warning:|error:" build.log   # G1
scripts/test.sh                                                                     # G2
rg -n "Proto\.|BELLHOP_PROTO" Sources Tests                                         # G3: no output
rg -n "Color\(hex:|\.white\.opacity\(" Sources/Bellhop -g '!Theme.swift' -g '!Snapshot.swift'   # G4: no output
rg -n "Gradient" Sources/Bellhop -g '!Snapshot.swift'                               # G5: no output
rg -n "Swatch|Texture|SurfaceModel|RowWash|PanelSurface|GradientWord|ShimmerLayer|GrainLayer|MarkBackdrop|TaskEmoji|EmojiPins|\.emoji\b|sparkle|SettingsTint\.(cream|coral)" Sources Tests   # G6: no output
.build/release/Bellhop --snapshot docs/screens                                      # G7, then the checklist
git status --short                                                                  # staged, nothing committed
```

`build.log` is scratch: write it to the session scratchpad, not the tree. Never run the binary
with any argument other than `--snapshot <dir>`; anything else launches the app. Do not pass
`--local-icons` for committed screenshots.

**Snapshot checklist** (open each PNG; compare with the reference renders in section 8)

| Shot | Must show |
|---|---|
| `0-idle-notch`, `6-collapsed-quiet` | A black notch-sized shape and nothing else. |
| `1-collapsed` | Flat dots in the left wing; one dot and a count in the right; no ring, glow or edge. |
| `2-peek-question` | `Question` in white with no dot; one amber dot, on the icon; a thin grey fuse; black to the bottom edge. |
| `3-expanded` | Black from top to bottom. One dot per live row on its icon, one in the header, no other colour. Asterisk tiles for Claude, `</>` for Codex. Every row shows `harness · model`. State labels grey. |
| `3-expanded-hover` | One grey rounded fill behind the hovered row; `Jump ↗`; no stroke or colour change. |
| `3-expanded-frozen-question` | Same treatment; the frozen row keeps its place. |
| `4-empty-history`, `5-empty-no-hooks` | Grey text on black; `Install` in white; 16 pt icons on history rows; no separators. |
| `7-expanded-working-only` | One blue dot on the icon; "Editing" in grey, not blue. |
| `10-expanded-long-title`, `11-peek-long-title` | The meta on its own line under the long title; the title is not cut by the meta. |
| `8-mark-sheet`, `9-state-legend` | No emoji. Three harness glyphs by five states; the deuteranopia row keeps the five dots apart. |
| `settings-*` (if present) | Flat black to the bottom edge, no fade or grain. Dots amber, green, red. No cream, coral or mint anywhere. A white `✓` for the selection. White waveform window. One white primary button in the clip editor. |

**Handoff:** the playbook's builder shape, then the paste block. Suggested line:
`feat(island): quiet native style, harness icons, state dots`.

## 7. Risks

- **R1. Brand icons in colour.** *2026-12-06 owner decision: provider icons in full colour*; the
  `.grayscale(1)` modifier is gone. A terracotta Claude icon beside the amber needs-you dot is the
  accepted cost. Snapshots and committed renders still use the fallback glyphs, never an installed
  icon (`theSnapshotPathUsesFallbackGlyphsNeverAnInstalledIcon`).
- **R2. Merge order.** `SettingsIslandFrame` uses `PanelSurface` and `SurfaceModel`, which this
  package deletes. If `feat/settings-views` merges after this package without section 5.14
  applied, the build breaks at that one call. Whoever merges second applies 5.14.
- **R3. Settings look is specified, not rendered.** Section 5.14 was written from the five
  `sp7-shots` renders and the branch's source; the builder's settings shots are its first render.
- **R4. Footer and remove button are mocks.** Their renders come from prototype stand-ins; the
  hygiene PR owns their layout and behaviour. The look in 5.9 and 5.10 does not depend on whether
  the history opens in place or as its own page.
- **R5. Thin colour-blind margin.** Needs-you against error is ΔE 25.6 under deuteranopia against
  a floor of 25. The test holds it; do not nudge either hex without rerunning it.
- **R6. The corner dot on a light icon.** A white app icon puts the dot's black ring on white.
  The stand-in render shows it reads; a real icon may differ slightly.

## 8. Evidence

Reference renders (prototype, fallback glyphs), in
`/private/tmp/claude-501/s/244453768034/scratchpad/design-quiet/final/`: `1-collapsed.png`,
`2-peek-question.png`, `3-expanded.png`, `3-expanded-hover.png`, `10-expanded-long-title.png`,
`4-history-open.png`, plus `0-idle-notch`, `5-empty-no-hooks`, `6-collapsed-quiet`,
`7-expanded-working-only`, `11-peek-long-title`, `9-state-legend` and
`extra-installed-icons-standin.png` (grey squares where installed icons would be; not logos).
The prototype's diff is `…/design-quiet/prototype.patch`. The scratchpad is not durable.

Placements tried, same build, in `…/design-quiet/`:

| Variant | State carried by | Verdict |
|---|---|---|
| A (`v1-A`) | Tinted label only | Colour only at the far right, as 11 pt text. |
| B (`v1-B`, `v2-B-color`) | Dot beside a grey label | Native, but `permission` plus a dot overflows the 64 pt column. |
| **C (`v1-C`, `v2-C-gray`)** | **Dot on the icon corner, grey label** | **Chosen.** |
| D (`v1-D`) | Corner dot and tinted label | Colour twice per row. |
| E (`v2-E`, `v2-E-color`) | Dot in a leading gutter | Clean, but costs 12 pt of title width and moves every text inset. |
