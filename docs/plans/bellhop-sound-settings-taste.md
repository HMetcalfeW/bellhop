# Bellhop: sound settings, the taste pass

One Sonnet builder, one work package. The playbook (`~/.claude/skills/playbook/SKILL.md`) binds
the builder: stage only, never commit, tests for the positive and the negative case, no files
outside the package.

This plan sits on top of `docs/plans/bellhop-quiet-style.md` (the "quiet plan"). It uses that
plan's tokens and rules and adds none. It changes how the sound settings are laid out and worded,
not what they do. Behaviour and data are specified by `docs/plans/bellhop-sound-settings.md` and
stay as they are.

Positions in this plan: **x** is measured from the island body's left edge (the body is 560 pt
wide), **y** from the bottom of the notch band (the settings page is 480 pt tall).

## 0. Decisions on record

Owner (verbatim where quoted):

1. "Configuring them works with my Apple Music lib; I like this as an MVP; we should have a design
   agent improve the taste here."
2. The old look was "too AI"; no emoji; quiet, native, considered work.
3. Standing from the sound-settings plan: each preview-based clip shows the track, the artist and
   a "Listen on Apple Music" link.

Architect decisions. Every one is `architect decided`; none needs Hunter. Where a decision
replaces a line of the quiet plan's section 5.14 it says so; 5.14 was written without a render
(its risk R3), and each replacement was rendered both ways (section 9).

| # | Decision | Why |
|---|---|---|
| D1 | **One grid for every settings page.** Fills and wells start at x 10; headers, tabs and page text at 20; a 16 pt mark column (dot, check, glyph) centred on 28; row text at 44; trailing content ends at 540. Rows are 32 pt, section headers 24, gaps 8. | Today text starts at 20, 36 and 39 depending on the list, and the field's text lines up with nothing. With one text edge, switching tabs moves nothing sideways and the field's text sits over the rows it filters. |
| D2 | **A sound's source is meta after its name, not a tag column.** `Blue in Green (0:42)  Miles Davis · Apple Music preview`. A plain built-in tone has no meta. | It is the session rows' own idiom (title, then meta in tertiary). The old right-hand column said "Built-in" six times in semibold: the common case labelled loudest. Where the sound came from now reads with the sound. |
| D3 | **On the main page the sound is primary and the moment label secondary.** Replaces 5.14 item 3's levels. | The label repeats three times and its dot already says which moment it is; the sound is the answer. Rendered both ways: with primary labels the eye lands on the repeated column and the sounds recede (`variants/A`). |
| D4 | **No artwork, anywhere.** A chosen track is its name, then artist and source. | Art would be the only photographic element in the island. In colour it breaks the hue rule (quiet A1); in grey at 16 to 32 pt it is mud. It exists for one of three sources only (a library read; a preview would need a new request to a new Apple host, which is a privacy change). The sound-settings plan already lists artwork as a non-goal. |
| D5 | **A hue-free switch replaces the "On" capsule; the volume percentage goes.** Replaces 5.14 item 7's capsule. | A capsule holding the word "On" is not a macOS control. The switch is white with a black knob when on, so it needs no green. macOS volume sliders show no number; the value stays in the accessibility value. |
| D6 | **The status line speaks only when there is something to say.** The five default hints are deleted. Lists run to the island's bottom edge. In the clip editor the line sits under the buttons. | Permanent text narrating the page ("Changes save as you make them.") is the "too AI" note in copy form. With no hint the band under a list was dead space, so the list takes it; text appearing there is now itself the signal. An export error belongs beside the button that caused it. |
| D7 | **The clip window is one framed object.** Replaces 5.14 clip item 2's "handles 2 pt". | Two full-height lines read as two handles, but the window only moves whole; Length is a strip. A rounded frame reads as one thing to slide (`variants/C`). |
| D8 | **The editor's heading is two lines:** the track, then `artist · source`; a file's name is SF Mono. Under the waveform: the viewport's two ends with the selected range between them. | "Blue in Green, Miles Davis  Apple Music preview  Listen on Apple Music" was three styles on one line. The ends anchor the well and show where the 30 s viewport sits in a long file; the range no longer repeats the length that the Length row shows. |
| D9 | **Filter and search look different.** Filter tabs carry `line.3.horizontal.decrease`; Search carries `magnifyingglass` and a `return` glyph in place of the "Search" link. | A magnifier on every tab promised a search that three tabs do not do. "Search" appeared three times on one screen (tab, placeholder, link). |
| D10 | **On a hovered saved clip the links take the length's place.** | Today "Listen on Apple Music" is drawn over the origin tag (56 pt is reserved for a 190 pt pair). History rows already swap meta for "Resume" on hover. |
| D11 | **No hairline under the tab row.** Replaces 5.14 item 9's last sentence. | Directly above the field's well it is a second bar; rendered both ways (`variants/B`). `Theme.hairline` then has no user in settings; leave the token alone (not this package's file). |
| D12 | **A blocked library's action is a secondary button**, not a link. Replaces 5.14 item 12 for this one action. | A quiet link is grey semibold text; under a grey message it does not look pressable, and here it is the only way forward. |
| D13 | **The header's slot crumb carries its moment's dot.** | It is the session header's idiom (`● 1 needs you`), and it ties the picker and editor to the row they came from. Still colour only in a dot. |
| D14 | **A title is never cut by its meta**, in settings as in session rows. The meta is whole, or 160, 104 or 64 pt with an ellipsis, or absent; only then does the title truncate. | A stress render clipped the meta to half a letter. The steps are fixed so the result is predictable. Consequence in risk R4. |
| D15 | **Typography of copy:** `…` not `...`; an en dash in ranges; curly quotes around a quoted term; fragments take no full stop, sentences do. Apostrophes in error messages are left (they live in files this package does not own). | Small, but it is what "considered" means at 11 pt. |
| D16 | **Saved clip names are shown as stored** (`Blue in Green (0:42)`). | The suffix is what tells two clips of one track apart, and changing how names are saved is data, not look. |
| D17 | **The main page stays a list of sections, not a 3 by 3 matrix.** Not rendered. | A matrix has 150 pt cells: no room for the artist, a hidden play target per cell, and 280 pt of the fixed 480 left empty. |
| D18 | **The editor's content stays stacked from the top**; the waveform is 112 pt. | Buttons pinned to the foot leave the void between the controls and their action (`variants/E`); a 144 pt waveform is heavier and no easier to aim (`variants/D`). Every other page also ends with its space at the foot. |

## 1. Goal

The sound settings read like the rest of the island after the quiet plan: one grid, text in four
levels, colour only in the moment dots, nothing explaining itself.

## 2. Non-goals: what is deliberately not changed

- **Behaviour.** Every `SettingsAction`, `SettingsEffect` and route; what a click on any control
  does; click-to-hear; the drag methods and what releasing a strip plays; holds; the cooldown.
- **Focus and keyboard rules** (sound-settings plan 3.9): the field takes focus only when clicked,
  Return submits a search, Esc closes, other keys are swallowed. The `return` glyph is the old
  "Search" target restyled.
- **The openURL allow-list** (https `music.apple.com` only) and `SettingsServices.swift`.
- **The file chooser**, the 3 s cap, the fade (range, steps, the 0.08 s floor), the 30 s viewport.
- **Sources and the network.** No new request, host or library read. No artwork (D4).
- **Stored data.** `sound-settings.json`, clip names, clip files.
- **Tab titles** ("Built-in", "My files", the library's own title, "Search") and the fixed
  settings size (560 by notch + 480).
- **Which controls are native regions** (one drag on the main page, one text field in the picker,
  the editor's strips) and which actions are list rows (`SettingsAction.inList`).
- **The quiet plan's tokens, hover and selection rules**, and every island file outside settings.
- A zoomed view for fine positioning in the editor: wanted (18 pt per second is coarse), but it
  is behaviour. Follow-up, not built here.

## 3. What was unconsidered (from the current renders)

| Area | What is wrong today |
|---|---|
| Hierarchy | Nine near-equal rows; the moment label (0.9) outranks the sound (0.65); the agent headers are the dimmest text on the page. |
| Source tags | "Built-in" six times in semibold at the far edge, 400 pt from the sound it describes; the one informative tag ("Apple Music preview") looks the same as the six that are not. No artist anywhere on the main page. |
| Alignment | Three text edges (20, 36, 39). The Songs switch sits 2 pt right of the rows under it. The header crumb ends at 542, everything else at 540. The field sits 2 pt under the tab hairline. |
| Density | Rows 30, headers 24, wells 26, strips 36: nothing shares a step. |
| Controls | An "On" word in a mint capsule; a percentage in tabular digits beside the slider; a mint "Search" link inside the field. |
| Copy | A hint line on every page; `...` for ellipses; a hyphen for a range; "No sounds match." / "No clips match." / "Nothing matches." for one state; "No previews found." in the list and again in the status line. |
| Play affordance | Nine triangles 4 pt off the right margin with no hover shape of their own. |
| Clip editor | Title, tag and link on one line in three styles; two cursor lines that suggest handles that do not exist; a mono read-out repeating the length; a third of the page empty below with the hint stranded at the foot. |
| Empty, loading, error | "Reading..." drawn over a dotted baseline; a blocked library's only action is a text link; an export error appears 300 pt from its button; errors coral. |
| Saved clips | The hover links overlap the origin tag. |

## 4. Tokens and metrics

**Tokens: only the quiet plan's section 3.** As landed on `feat/quiet-style` at the time of
writing they are `Theme.text1`…`text4` (`TextLevel`), `fillHover`, `fillRaised`, `fillStrong`,
`fillWindow`, `HoverFill(hot:radius:)`, `HoverDisc(hot:)`, and the state hexes. If a name differs
at merge, use what `Theme.swift` has. Below, primary, secondary, tertiary and quaternary mean
`text1` to `text4`. No new colour, no opacity literal, no gradient (quiet gates G4, G5).

| Use | Token |
|---|---|
| Sound names, titles, selected tab, typed text, the check, lit waveform bars, the window's frame, error text | primary |
| Moment labels, Back, the crumb, links at rest, strip values, the selected range, a blocked message, the off knob | secondary |
| Meta, section headers, trailing notes, glyphs at rest, placeholders, notes, "None", the viewport's ends | tertiary |
| Waveform bars outside the window | quaternary |
| Row and control hover; field and waveform wells | `fillHover` |
| Secondary button | `fillRaised` |
| Strip track, the off switch, the overview's viewport | `fillStrong` |
| Inside the clip window | `fillWindow` |
| Moment dots, 6 pt | needs you `needsYou`, finished `yourTurn`, error `error` |

**Type** (quiet 3.2 roles): page title and editor title SF Pro 13 semibold; row text 12 regular;
meta, notes at the trailing edge and times 11 regular (tabular for digits); headers, tabs' second
level, links and strip labels 11 semibold; tabs, Back and the crumb 12 semibold; SF Mono 12.5
medium for a file name as the editor's title, and nowhere else.

**`SettingsMetrics`** (all change; each is a multiple of 8 except control heights):

| Constant | Was | Now |
|---|---|---|
| `rowHeight` | 30 | 32 |
| `playRowHeight` | 40 | 40 |
| `tabRowHeight` | 30 | 32 |
| `fieldRowHeight` | 30 | 40 (well 28: 8 above, 4 below) |
| `sectionHeaderHeight`, `sectionGap`, `pageInset` | 24, 8, 8 | unchanged |
| `statusHeight` | 28, always | 28, only with a notice |
| `titleHeight` | 30 | 48 |
| `overviewHeight` | 12 | 16 |
| `waveformHeight` | 96 | 112 |
| `readoutHeight` | 24 | 24 |
| `stripHeight` | 36 | 32 |
| `buttonRowHeight` | 36 | 28, with `buttonGap` 16 above |
| `mainHeight` | 442 | 440 = 16 + 40 + 8 + 3 × (24 + 96) + 16 |
| `pickerListHeight` | 376 | 400 = 480 − 8 − 32 − 40 (no notice); the view lets the list fill instead of fixing it |
| `clipHeight(showsOverview:)` | 302 / 322, status included | 324 / 348, without a notice |

Grid constants (new, in `SettingsView.swift`): page inset 10, row padding 10, mark column 16,
gap 8, the main page's label column 72 (sounds start at 124).

## 5. Per-screen specs

### 5.1 Shared pieces

- **Row** (`SettingsRowLayout` in the prototype): `[mark 16][8][content]`, 10 pt padding each
  side, 32 pt tall, `HoverFill` radius 10 behind the whole row from x 10 to 550.
- **Title and meta** (`TitleMeta`): title 12 regular, meta 11 regular tertiary 8 pt after it,
  first baselines aligned, fitting by D14. It takes layout priority over the row's spacer.
- **Trailing note**: 11 regular tabular, tertiary, never truncated.
- **Section header**: 11 semibold tertiary at x 20, 24 pt tall, text 5 pt above the bottom.
- **Note** (empty and waiting states): 12 regular tertiary at x 44, one row tall.
- **Check**: `checkmark` 10 bold primary, centred in the mark column; the label does not change.
- **Link**: 11 semibold secondary; pointer on it: primary over a radius-6 fill, 22 pt tall in a
  24 pt target, 6 pt side padding. Not underlined, never coloured; "Delete" is the same link.
- **Secondary button**: 28 tall, radius 8, 12 pt side padding, 12 semibold primary on
  `fillRaised`, an optional 9 pt glyph 6 pt before the label; hovered: a stacked `HoverFill`.
- **Primary button** (one per page at most): fill primary, label black; hovered: white.
- **Switch**: capsule 28 × 16, knob 12 inset 2. On: track primary, knob black, at the right. Off:
  track `fillStrong`, knob secondary, at the left. Moves over `Motion.rowHover`. Its target is
  44 × 28 with a radius-8 `HoverFill`; the switch, not the target, ends at x 540.
- **Strip**: track 4 pt `fillStrong`, filled part secondary, knob 12 pt white (quiet 5.14 item 8).
- **Status line**: nothing when `model.status.text` is empty. Otherwise 28 pt, 11 regular at
  x 20, two lines at most; an error primary, a notice tertiary.

### 5.2 Header band (in the notch band, all routes)

Left: `chevron.left` 10 semibold, 5 pt, "Sounds" 12 semibold; secondary, primary over a 24 pt
radius-8 fill when hovered; glyph at x 20; 28 pt target. Right, in the picker and the editor: a
6 pt dot in the slot's moment colour, 6 pt, `Codex · Finished` 12 semibold secondary, ending at
x 540. On the main page the right is empty.

### 5.3 Main (`settings-main`, `-hover`, `-off`, `-long`)

| y | What |
|---|---|
| 8–48 | "Play sounds" 13 semibold primary at x 20. At the right: speaker glyph 11 pt tertiary in an 18 pt box (`speaker.wave.2.fill`, or `speaker.slash.fill` when off), 8 pt, the volume strip 160 × 24, 16 pt, the switch ending at 540. Glyph and strip at 40 % when off. No percentage. |
| 56–176 | "Claude" header (24), then three rows (32 each). |
| 184–304 | "Codex". |
| 312–432 | "Other agents". |
| after | The status line, if any. Nothing else. |

A slot row: the moment's 6 pt dot centred on x 28; the moment 12 regular secondary in a 72 pt
column from x 44; from x 124 the sound as title and meta (D2, D14), the sound primary; a 22 pt
gap kept for the play glyph. A silent slot shows "None" in tertiary, no meta, no play glyph. A
missing sound shows the default's name with the meta `Default · chosen sound missing` in primary.

Play: `play.fill` 9 pt tertiary in a 22 pt disc inside a 28 pt target at the row's right end
(glyph ending at x 540); pointer on it: primary over `HoverDisc`, stacked on the row's fill.
Accessibility: the row's label gains the sound and its meta
("Codex, Finished, Blue in Green (0:42), Miles Davis · Apple Music preview"); the strip gets the
value "35 percent".

### 5.4 Picker chrome (every tab)

| y | What |
|---|---|
| 8–40 | Tabs, 12 semibold, 10 pt side padding, 4 pt apart, the first label at x 20. Selected primary; others tertiary, secondary over a 24 pt radius-8 fill when hovered. No hairline. |
| 48–76 | The field's well: x 10–550, radius 8, `fillHover`. Glyph 11 medium tertiary centred on x 28: `line.3.horizontal.decrease` on Built-in, My files and a library; `magnifyingglass` on Search. Text at x 44: placeholder tertiary, typed primary. On Search only, at the right: `return` 10 semibold tertiary in a 22 pt disc inside a 28 pt target (primary over `HoverDisc` when hovered), accessibility label "Search", target `.submitSearch`. |
| 80–480 | The list, to the island's bottom edge. Live, its content has 8 pt of bottom inset so the last row scrolls clear. With a notice, the status line takes the last 28 + 8 pt and the list ends above it. |

### 5.5 Built-in (`settings-builtin`, `-nomatch`)

Fixed rows (hidden while filtering, as today): "None"; then "Default" with the default's name as
meta (`Default  Bottle`), ticked when the slot has no choice of its own. Then per root a section
header and its tones: check column, name, and at the trailing edge the tone's group as a note,
replaced by the "Clip…" link while a long tone is hovered. Nothing matches: the note "No matches".

### 5.6 My files (`settings-files`, `-empty`)

"Choose a file…": `folder` 11 pt tertiary in the mark column, label 12 primary. "Saved clips"
header. A clip row: check, name, meta = its source (D2), and at the trailing edge its length
(`1.8 s`) as a note. Hovered: the length is replaced by the links "Listen on Apple Music" (only
for a preview with a store link) and "Delete", ending at x 540; the row's own text gives way by
D14 and nothing overlaps. Reserve the links' exact width in the row (the prototype lays out a
hidden copy; hide that copy from accessibility). No clips: "Clips you save appear here." Filter
matches nothing: "No matches". The filter matches the name and the meta shown.

### 5.7 Library (`settings-library`, `-playlists`, `-open`, `-loading`, `-blocked`)

- **Ready.** Where other tabs have a section header (24 pt, x 20, 11 semibold): "Songs" and
  "Playlists", the selected one primary, the other tertiary (secondary over a radius-6 fill when
  hovered), each with 8 pt side padding so the first word sits at 20. The library's second
  action, if it has one, is a link at the right ending at 540.
- **Songs.** Rows at x 44: title, the artist as meta; at the trailing edge "Finding preview…"
  while one is being found, or "No preview" (and then the title drops to secondary).
  "Load more" (or "Reading…") is a row in secondary, primary when hovered.
- **Playlists.** Name; trailing the count as a note, then `chevron.right` 9 semibold tertiary.
- **Open playlist.** The header line becomes `‹ Playlists` (chevron 9 semibold, tertiary, the
  target) and the playlist's name in 11 semibold primary.
- **Loading:** the note "Reading your library…". **Empty:** "No songs in your library" /
  "No playlists". **Filter matches nothing:** "No matches".
- **Blocked.** At x 44, 9 pt under the field's row: the library's message, 12 regular secondary,
  line spacing 2, at most 400 pt wide; 12 pt below, its action as a secondary button; if the
  action asks for text, 12 pt below, "Type it in the field above, then press Return." in 11
  tertiary.

### 5.8 Search (`settings-search`, `-idle`, `-none`, `-error`)

- **Before a search:** the hint at x 44, 12 regular tertiary, line spacing 2, at most 400 pt wide.
- **Searching:** the note "Searching…".
- **Results:** header "Apple Music previews"; rows at x 44: title, meta `Artist · Album` (the
  album is what tells two recordings apart). No per-row tag. Trailing "Downloading…" on the row
  being fetched.
- **None:** one note, `No previews for “term”`. The model stops setting the duplicate notice.
- **Error:** the status line (5.1), primary.

### 5.9 Clip editor (`settings-clip`, `-long`, `-loading`, `-error`, `-notice`)

| y | What |
|---|---|
| 8–56 | Heading at x 20: title over meta, 3 pt apart. A track: its name in 13 semibold, meta `Artist · Apple Music preview` (or the artist alone for a local file from the library). A chosen file: its name in SF Mono 12.5 medium, meta "Your file". A built-in tone: its name, meta "Built-in". At the right, for a preview with a store link: the link "Listen on Apple Music", centred on the heading, ending at 540. |
| 64–80 | Only for a source longer than 30 s: the overview, a well x 10–550, radius 6, `fillHover`; bars 1.5 pt at 3 pt pitch, tertiary; the viewport a `fillStrong` lozenge, radius 4, inset 2 pt top and bottom. The rest then moves down 24 pt. |
| 64–176 | The waveform well: x 10–550, radius 10, `fillHover`. Bars 2 pt at 4 pt pitch, rounded, at most 42 pt either side of the middle; quaternary outside the window, primary inside. The window: a rounded rectangle 4 pt inside the well's top and bottom, radius 5, filled `fillWindow`, framed 1.5 pt in primary. No edge lines. |
| 176–200 | The time line, 11 regular tabular: the viewport's start at x 20 and end at 540 in tertiary (`0:00`, `0:30`); centred, the selected range in secondary (`0:12.4 – 0:14.2`). |
| 208–272 | "Length" and "Fade", 32 pt each: label 11 semibold tertiary in a 56 pt column at x 20, 8 pt, the strip, 8 pt, the value 11 tabular secondary right-aligned in 48 pt ending at 540. |
| 288–316 | Buttons: "Play" (secondary, `play.fill`) from x 20; "Use for Codex · Finished" (primary) ending at 540. |
| 324–352 | The status line, only after a failed export. |

- **Loading:** the well holds only "Reading…" (11 tertiary, centred): no bars, no window, until
  the peaks arrive. The strips and buttons are as usual.
- **Cannot be clipped:** the heading, then at y 64 the error's message, 12 regular primary, line
  spacing 2, at most 440 pt wide. No well, strips or buttons; only Back.
- Canvas colours come from `TextLevel.color(increased:)`, so Increase Contrast lifts the bars and
  the frame with the text.
- Accessibility: the well's value is the range; each strip's value is its read-out.

## 6. Exact copy

| Where | Was | Now |
|---|---|---|
| Status line, main | Changes save as you make them. | nothing |
| Status line, Built-in / My files / library / Search | Click a sound to use it and hear it. / Clips you make are kept here. / Pick a song to clip its Apple Music preview. / Results are Apple Music previews. | nothing |
| Status line, editor | Drag the window to choose the part to keep. | nothing |
| Main row, a built-in tone | tag `Built-in` | no meta |
| Main row and saved clip, your own file | `Your file` | `Your file` |
| The same, a library song clipped from its own file | `Your file` | the artist, e.g. `Miles Davis` |
| The same, a preview | `Apple Music preview` | `Miles Davis · Apple Music preview`; `Apple Music preview` when the artist is blank |
| The same, a clip of a built-in tone | `Built-in clip` | `Built-in` |
| Main row, silent | sound `None`, no tag | sound `None`, no meta |
| Main row, missing | `Missing, using default` | `Default · chosen sound missing` |
| Volume | `35%` | not drawn; accessibility value `35 percent` |
| Play sounds | `On` / `Off` in a capsule | a switch; accessibility labels `Sounds on` / `Sounds off` unchanged |
| Built-in, default row | `Default (Bottle)` | `Default` with meta `Bottle` |
| Filter matches nothing | `No sounds match.` / `No clips match.` / `Nothing matches.` | `No matches` |
| Search placeholder | `Search Apple Music previews` | `Search Apple Music` |
| Search submit | link `Search` | `return` glyph, accessibility label `Search` |
| Search result row | trailing `Apple Music preview` | meta `Miles Davis · Kind of Blue` |
| Search, nothing found | list `No previews found.` and notice `No previews found for "x".` | list only: `No previews for “x”` |
| Song row | `No preview available` | `No preview` |
| Ellipses | `Clip...`, `Choose a file...`, `Reading your library...`, `Reading...`, `Searching...`, `Finding preview...`, `Downloading...` | the same with `…` |
| Editor heading | `Blue in Green, Miles Davis` + `Apple Music preview` + link | `Blue in Green` over `Miles Davis · Apple Music preview`; the link at the right |
| Editor read-out | `0:12.4 - 0:14.2 · 1.8 s` | `0:00` · `0:12.4 – 0:14.2` · `0:30` (en dash, U+2013) |

Unchanged, word for word: "Sounds", "Play sounds", the agent and moment names, the tab titles,
"Filter sounds", "Filter clips", "Filter songs", "None", "Saved clips", "Clips you save appear
here.", "Songs", "Playlists", "Load more", "No playlists", "No songs in your library", the search
hint, "Apple Music previews", "Listen on Apple Music", "Delete", "Length", "Fade", "Play",
"Use for Codex · Finished", "Type it in the field above, then press Return.", the read-outs
`1.8 s` and `0.08 s`, and every error message (`ClipError`, `PreviewError`, `MusicLibrary`).

## 7. Work package WP1: sound settings taste

**Dependencies:** the quiet plan's WP1 is merged into the base. Start from a branch that contains
it; if `Theme.text1` does not exist in the base, stop and report rather than building on
`origin/main`. No other package runs beside this one.

**Reference, not a base:** `/private/tmp/claude-501/s/244453768034/scratchpad/design-sounds/prototype.patch`
(against `origin/main` at `eec7a02`). It contains `ProtoQuietTokens.swift` (stand-ins for the
quiet tokens), `Proto` variant switches and a string-keyed `demoState`. None of those ship: write
the views against the real tokens, with the chosen variant only (quiet gate G3). The scratchpad is
not durable.

**Files owned**

- `Sources/Bellhop/SettingsView.swift`, `Sources/Bellhop/ClipEditorView.swift`: all of it.
- `Sources/Bellhop/SettingsModel.swift`, these parts only:
  1. `SlotRow`: `tag` becomes `detail`.
  2. `status`: the notice, else empty text. `SettingsRows.mainStatus` and `defaultStatus` deleted.
  3. `LibraryState.placeholder`, `songNote`: copy (section 6).
  4. `savedClips()`: matches the name and `sourceDetail`.
  5. `submitSearch`: the line that sets the "No previews found for" notice is removed. It is the
     only line of non-text model code this package touches.
  6. `ClipDraft.readout` and `SettingsRows.readout`, `tag`, `originTag` deleted; added
     `SettingsRows.missingDetail`, `detail(_:settings:)`, `sourceDetail(_:)`, `heading(_:)`
     (title, meta, is-a-file-name; from `origin.track` and `origin.artist`, not by splitting
     `title`), `range(_:)`; `row(_:…)` fills `detail`.
  7. `SettingsMetrics`: section 4.
  8. The demo: named states for every shot in the render list, as a `CaseIterable` enum, built
     from fixed data as today (nothing read from this Mac, nothing played).
- `Sources/Bellhop/Snapshot.swift`: `writeSettingsShots` only.
- `Tests/BellhopTests/SettingsViewTests.swift`, `Tests/BellhopTests/SettingsModelTests.swift`.
- `docs/screens/settings-*.png` (regenerated), `README.md` (only the Sounds section, where it
  quotes the "Apple Music preview" tag or the status text).

Not owned, do not edit: `SettingsTypes.swift`, `SettingsServices.swift`, `NativeInput.swift`,
`Theme.swift`, `Marks.swift`, the sources, player and stores, and every island file.

**Spec:** sections 4, 5 and 6.

**Tests** (Swift Testing)

Positive:

- `sourceDetail`: preview with artist, preview with a blank artist, file, file with an artist,
  tone give the five strings of section 6.
- `detail` is empty for a built-in tone and for `.none`.
- A missing slot's row: the default's name, `detail == "Default · chosen sound missing"`,
  `missing == true`.
- `heading`: a preview gives (track, `Artist · Apple Music preview`, false); a chosen file gives
  (its name, `Your file`, true); a library song's own file gives (track, artist, false); a tone
  gives (its name, `Built-in`, false).
- `range`: `0:42.3 – 0:44.1`, `0:00.0 – 0:03.0`, `0:59.5 – 1:00.5` (the old read-out cases).
- `status` is the notice when there is one.
- Metrics: `mainHeight == 440`; `clipHeight(showsOverview: true) + statusHeight + sectionGap <=
  SettingsLayout.height`; `pickerListHeight >= 12 * rowHeight`.
- Existing layout tests keep passing unchanged: every route is the same height; the main page
  hosts at `mainHeight`; one drag region on the main page, one text region in the picker, the
  editor's three strips with the waveform `waveformHeight` tall; snapshots publish none. (They
  pass against the prototype: 12 of 12 in `SettingsViewTests`.)
- `everyDemoStateRendersAtTheIslandSize`: each demo state renders an image of the island's size.
- `aSlotRowDrawsItsMomentDotInTheMarkColumn`: on the rendered main page, for each of the nine
  rows, the pixel at (ear + 28, notch + 56 + 128 × section + 24 + 32 × row + 16) is the moment's
  colour within 2 per channel.
- `theCrumbCarriesTheMomentDot`: in the picker and the editor one coloured cluster exists and it
  is in the notch band.
- `theWaveformFollowsIncreaseContrast`: a lit bar's pixel is brighter under Increase Contrast.
- The saved-clip filter finds a clip by its artist.

Negative:

- `hueAppearsOnlyInsideSettingsDots` (main, each picker tab, the editor): every pixel in the
  island body with chroma above 24 lies within 5 pt of a dot centre. Main has exactly nine
  clusters, the other pages exactly one.
- With no notice `status.text` is empty on every route and tab, and the main page with a notice
  hosts 28 pt taller than without.
- After a search that finds nothing, `status.text` is empty and `search.term` holds the term.
- A silent slot's row has empty `detail`; rendered, its row has no lit pixel right of x 500.
- A loading draft's well has no primary-level pixel (no bars, no frame).
- A draft that cannot be clipped publishes no native region (existing test).
- `sourceDetail` with a whitespace-only artist falls back as if there were none.
- Removed with their subjects: the assertions on `tag` (`SettingsModelTests` lines 278, 312, 324,
  337–339, 1031, 1047, 1068, 1403–1405), on the default status (242–244), on `readout` (861,
  1348–1351, 1429), on `Finding preview...` (601) and on the no-result notice (753). Replace each
  with its `detail`, `range` or copy equivalent; do not just delete it.

Output paths, each covered: main, Built-in, My files, library, Search, editor; ready, empty,
loading, blocked, error and long-source states (the demo states); snapshot twin against live
drawing (the native-region tests); normal against Increase Contrast (the waveform test; the text
levels are the quiet plan's).

**Acceptance commands** (in the builder's worktree root; logs go to the scratchpad)

```sh
swift build -c release 2>&1 | tee "$SCRATCH/build.log"; ! rg -n "warning:|error:" "$SCRATCH/build.log"
scripts/test.sh
rg -n "Proto\.|BELLHOP_PROTO|ProtoQuiet" Sources Tests                          # no output
rg -n "Color\(hex:|\.white\.opacity\(|Gradient" Sources/Bellhop/SettingsView.swift Sources/Bellhop/ClipEditorView.swift   # no output
rg -n 'defaultStatus|mainStatus|originTag|readout\(|\.tag\b' Sources Tests      # no output
rg -n '\.\.\."' Sources/Bellhop/SettingsView.swift Sources/Bellhop/ClipEditorView.swift Sources/Bellhop/SettingsModel.swift   # no output
git diff --stat HEAD -- Sources/Bellhop/SettingsTypes.swift Sources/Bellhop/SettingsServices.swift Sources/Bellhop/NativeInput.swift   # no output
.build/release/Bellhop --snapshot docs/screens
git status --short                                                              # staged, nothing committed
```

Never run the binary with any argument other than `--snapshot <dir>`; anything else launches the
app. Do not pass `--local-icons`.

**Render list** (all written by `--snapshot`; open each and compare with the reference of the
same name in section 9)

| Shot | Must show |
|---|---|
| `settings-main` | Sounds in white from x 124, labels grey, one dot per row on x 28, no tag column, a white switch, no percentage, nothing under the last row. |
| `settings-main-hover` | One fill behind the hovered row and a disc behind its play glyph; no other change. |
| `settings-main-off` | Switch dark with its knob at the left, strip dimmed, `speaker.slash`; one row reading `Submarine  Default · chosen sound missing`. |
| `settings-main-long` | A long clip name shown whole with no meta, and no half-cut glyph anywhere. |
| `settings-builtin` | No hairline; filter glyph; `Default  Bottle` ticked in white; names at x 44; the list cut by the island's edge. |
| `settings-builtin-nomatch` | "No matches" at x 44. |
| `settings-files` | The hovered clip's links at the right, its meta shortened with an ellipsis, nothing overlapping; the other row's length at the right. |
| `settings-files-empty` | "Clips you save appear here." |
| `settings-library` | "Songs" white, "Playlists" grey at x 20; rows at 44; `No preview` on a dimmed row. |
| `settings-library-playlists`, `-open` | Counts with chevrons; `‹ Playlists  Late Night Jazz`; "Finding preview…" on one row. |
| `settings-library-loading`, `-blocked` | The note; the message with one raised button under it. |
| `settings-search` | Magnifier, the `return` glyph, `Artist · Album` meta, no per-row tag. |
| `settings-search-idle`, `-none`, `-error` | The hint; `No previews for “blue in grene”` once; the error in white at the foot with "Downloading…" on a row. |
| `settings-clip` | Two-line heading with the link at the right; a framed window with white bars; `0:00`, the range, `0:30`; one white button. |
| `settings-clip-long` | A mono file name; the overview in its own well with the viewport marked; `1:00` and `1:30`. |
| `settings-clip-loading`, `-error`, `-notice` | "Reading…" alone in the well; the message with no controls; the export error directly under the buttons. |
| every shot | Flat black to the bottom edge; colour only in 6 pt dots; text edges at 20 and 44, right edge at 540. |

**Handoff:** the playbook's builder shape, then the paste block. Suggested line:
`feat(settings): one grid, quieter copy and a framed clip window for sound settings`.

## 8. Risks

- **R1. Prototyped on stand-in tokens.** The prototype mirrors the quiet tokens' names and values
  on `origin/main`; it was not built on `feat/quiet-style`, which was in flight. The builder's
  render is the first on the real tokens.
- **R2. Six lines of the quiet plan's 5.14 are replaced** (items 3, 7, 9 and 12 in part, clip
  item 2, and the status line now absent by default). If the quiet package added a test that pins
  one of them, update it in this package and list it under DEVIATIONS.
- **R3. The list reaches the island's edge.** The list region grows by 36 pt. Check on device
  that a click in the last 8 pt selects the row under it. The controller's hit test uses the
  body's rectangle, not the rounded shape, so about 4 by 2 pt at each bottom corner, outside the
  shape, now selects the bottom row. Accepted (lead decision).
- **R4. A very long clip name hides its artist on that row** (D14). The artist and the link still
  show in the editor and on shorter names, and the accessibility label always carries them. If
  the owner wants the attribution guaranteed on every row, the fix is a second line for such
  rows, which changes row heights; not done here.
- **R5. `ViewThatFits` builds up to five candidates per row.** Lists are lazy, so only visible
  rows pay. If scrolling a large library stutters, replace it with one measured `Layout`; the
  rule (D14) stays.
- **R6. Twenty-two settings shots** in `docs/screens` instead of five.
- **R7. "My files" filter now matches the meta shown** (so the artist is found, and "Built-in
  clip" no longer is). It follows the visible text; noted because it is the one filter result
  that differs.

## 9. Evidence

All under `/private/tmp/claude-501/s/244453768034/scratchpad/design-sounds/` (not durable):

- `before/settings-*.png`: the page on `origin/main`.
- `final/settings-*.png`: the 22 reference renders, same names as the render list.
- `prototype.patch`: the prototype's diff.
- `tools/check.swift`: measures where hue and content fall in a render. On the final renders
  every coloured cluster is a 6 pt dot (nine on main, one elsewhere) and content runs from x 20
  to 540.
- `proto-viewtests.log`: `SettingsViewTests`, 12 of 12 passing against the prototype. The rest of
  the suite was not run on the prototype; the model tests that pin old copy are expected to fail
  until this package updates them.

Variants rendered on the same build, in `variants/`:

| Variant | Verdict |
|---|---|
| A. Moment labels primary, sounds secondary (quiet 5.14 item 3) | The repeated labels dominate. Rejected (D3). |
| B. Hairline under the tabs | A second bar over the field. Rejected (D11). |
| C. Window as two edge lines (quiet 5.14) | Reads as two handles. Rejected (D7). |
| D. Waveform 144 pt | Heavier, no gain. Rejected (D18). |
| E. Buttons pinned to the foot | The void moves between controls and action. Rejected (D18). |
