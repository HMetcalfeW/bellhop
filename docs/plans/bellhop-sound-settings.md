# Bellhop: in-island Settings, starting with sounds

Plan for up to four parallel Sonnet builders. It builds **after** the last package of
`docs/plans/bellhop-codex-and-hardening.md` (the "hardening plan": WP5 and WP6) is staged and that
plan's section 7 gates are green. The playbook (`~/.claude/skills/playbook/SKILL.md`) binds every
builder: stage only, never commit, no files outside the package, tests for the positive and the
negative case.

Day 1 is sections 1-8. **Phase 2 (Spotify) is section 9 and is not built now.**

## 0. Decisions on record

User decisions (final):

1. Settings live inside the island. There is no preferences window.
2. Sounds are chosen per agent (claude, codex, a fallback for other agents) and per moment
   (needs you, finished, error). Defaults differ by agent.
3. Day-1 sources: built-in macOS tones; clips of your own audio files; clips of Apple's 30 s
   catalog previews, reached either by browsing your Apple Music library or by catalog search.
4. Spotify library browsing is wanted but is Phase 2.

Lead decisions that bind this plan:

5. "Connect a library" means browsing it to pick a song. The audio is always Apple's public 30 s
   preview of that song, trimmed locally. Bellhop never streams, captures or records service
   audio and never drives the user's player.
6. Keyboard uses the hardening plan's mechanism and nothing else: a click-opened island is key
   (`canBecomeKey` true only then, still `.nonactivatingPanel`); on close key goes back to the
   previous app. The island is click-opened whenever settings are open.
7. The window may be a fixed-size click-through panel (about 664 x 760) or may resize per mode.
   Settings must work with either.
8. Nothing inside an open island closes it. Close is a click outside, Esc, or 300 ms after the
   pointer leaves. The pointer leaving must not close the island while a settings text field is
   focused, a drag is in progress, or the file chooser is up.
9. Visual language follows the hardening plan's 3.8: sentence-case headers in SF 11 semibold at
   0.42, mono only for machine strings, no wordmark, no legend.
10. Defaults: needs-you audible, finished quieter, error distinct, master volume about 0.35, a
    per-moment cooldown of about 10 s.

## 1. Goal

A gear in the open island's header band switches the island into a settings view where each
agent's three moments can each be given a sound, and the island plays that sound when the moment
happens.

Acceptance for the whole run (exact commands in section 7):

1. `swift build -c release` from a clean build prints zero warnings.
2. `scripts/test.sh` is green, including every test this plan adds; no test plays audio, touches
   the network, opens a panel or URL, or reads the real Music library.
3. `.build/release/Bellhop --snapshot <dir>` renders the hardening plan's shots plus five
   settings shots (main, built-in, library, search, clip editor).
4. With no configuration, a Claude session and a Codex session that need you sound different.

## 2. Non-goals

- Spotify (section 9), MusicKit, any login or developer token.
- Moving "Open on Hover", "Open at Login" or the hook items out of the right-click menu.
- Keyboard navigation of settings lists (arrows, digits). Typing, Return and Esc only.
- Artwork in search results, clip renaming, clip loudness normalisation, per-slot volume.
- Reading Focus / Do Not Disturb state (no public API without an entitlement).
- `~/Library/Sounds` and `/Library/Sounds` as extra tone roots.
- Regenerating `docs/screens/*.png`, changing `scripts/build.sh`, committing or pushing.
- Any network call, panel, real-library read or real `~/Library` write from a builder or a test.

## 3. Design

### 3.1 What this plan relies on from the hardening plan

| Relied on | Used for |
|---|---|
| `IslandTarget`, `.islandTarget(_:)`, `ui.targets`, `ui.hovered`, `ui.listRegion`, `\.islandPerform` | every click in settings |
| `InteractionPolicy.click` and `Motion.rowClickGuard` | the gear and settings targets |
| `set(_:opener:)` with `.click`; the key flag behind `IslandPanel.canBecomeKey`; key handed back on close | typing in the search field |
| `Metrics.bodySize/frameSize/windowSize/panelSize(notch:)`; the geometry test | settings size |
| the 300 ms leave timer, the global click monitor, the function that sets `ignoresMouseEvents` | the holds in 3.9 |
| `Motion` constants for the open spring, content in/out and row hover fill | every settings transition; this plan adds none |
| `store.onTransition` and the place `Chime.play` is called today | playback |
| `Paths.support`, `TestEnv.support` | storage and tests |

If a name differs in the landed code, the hook is the equivalent point. If a concept is missing
(for example the key flag), the package stops and the question goes back to the architect.

### 3.2 Facts measured for this plan

Measured offline on this Mac (macOS 26.6.2, Swift 6.3.3) with throwaway scripts; nothing played.

| Fact | Consequence |
|---|---|
| `AVAudioPlayer` and `AVAudioFile` open `.aiff`, `.caf` and `.m4r` with no type hint | one playback path for every built-in tone |
| `/System/Library/Sounds`: 14 files, longest 2.2 s. AlertTones: 59 files in subfolders (`Classic`, `Modern`, `EncoreInfinitum`, root), 10 longer than 3 s, longest 7 s. Ringtones: 78 files, 74 longer than 3 s, longest 68 s | playback is capped at 3 s (3.4) |
| `AVAssetExportSession` with an audio-mix volume ramp and a time range that does not start at 0 plays the first 20 ms at 0.64 of full level instead of about 0.05: an audible click | **not used** (3.5) |
| Reading the range with `AVAudioFile`, scaling samples, and writing AAC `.m4a` with `AVAudioFile` gives an exact linear envelope and the exact length, in 1-2 ms | the export path (3.5) |
| `AVURLAsset` refuses valid m4a bytes under a `.tmp` name (-11828); garbage and empty files throw -11829 | downloads are saved as `.m4a`; both errors map to "unreadable" |

Not measured, because doing so needs the network, the real Music library or keyboard focus on a
live desktop: the iTunes Search and Lookup responses, `ITLibrary` permission behaviour, and the
key hand-back. Each is a risk in section 8 with a manual check in section 6.

### 3.3 Data model and persistence (`SoundSettings.swift`)

```swift
enum SoundMoment: String, Codable, CaseIterable {
    case attention, finished, error
    init?(phase: Phase, from old: Phase)   // attention -> .attention; error -> .error;
                                           // yourTurn after working -> .finished; else nil
    var label: String          // "Needs you", "Finished", "Error"
    var gain: Float            // 1.0, 0.6, 1.0
    var cooldown: TimeInterval // 10, 10, 10
    var priority: Int          // attention > error > finished
}
enum SoundAgent {
    static let buckets = ["claude", "codex", "other"]
    static func bucket(_ agent: String) -> String   // unknown agents -> "other"
    static func label(_ bucket: String) -> String   // "Claude", "Codex", "Other agents"
}
enum SoundChoice: Codable, Hashable { case none, builtin(String), clip(String) }
struct ClipOrigin: Codable, Hashable {   // attribution
    enum Kind: String, Codable { case file, preview, tone }
    var kind: Kind; var name: String?; var track: String?; var artist: String?; var store: String?
}
struct ClipMeta: Codable, Identifiable, Equatable {
    var id: String; var name: String; var file: String      // "<id>.m4a" inside Sounds/
    var duration: TimeInterval; var created: Date; var origin: ClipOrigin
}
struct SoundSettings: Codable, Equatable {
    static let currentVersion = 1
    var version = currentVersion
    var enabled = true
    var volume = 0.35
    var choices: [String: [String: SoundChoice]] = [:]   // bucket -> moment raw value; sparse
    var clips: [ClipMeta] = []
    static func initial(legacySound: Bool?) -> SoundSettings
    func choice(bucket: String, moment: SoundMoment) -> SoundChoice    // explicit, else default
    mutating func set(_ c: SoundChoice?, bucket: String, moment: SoundMoment)  // nil = default
    mutating func removeClip(_ id: String)   // also resets every slot that used it
}
enum SoundDefaults { static func choice(bucket: String, moment: SoundMoment) -> SoundChoice }
@Observable final class SoundSettingsStore {
    init(file: URL = Paths.support.appendingPathComponent("sound-settings.json"),
         legacySound: () -> Bool? = { UserDefaults.standard.object(forKey: "sound") as? Bool })
    private(set) var settings: SoundSettings
    var clipsDir: URL                                   // <support>/Sounds, created on first use
    func update(_ change: (inout SoundSettings) -> Void)   // mutate, then atomic write
}
```

On disk (`~/Library/Application Support/Bellhop/sound-settings.json`):

```json
{ "version": 1, "enabled": true, "volume": 0.35,
  "choices": { "codex": { "finished": { "kind": "clip", "id": "6F1E" } },
               "claude": { "error": { "kind": "none" } } },
  "clips": [ { "id": "6F1E", "name": "Blue in Green (0:42)", "file": "6F1E.m4a", "duration": 1.8,
               "created": 786000000,
               "origin": { "kind": "preview", "track": "Blue in Green", "artist": "Miles Davis",
                           "store": "https://music.apple.com/..." } } ] }
```

`SoundChoice` has a hand-written `Codable` (`kind` plus `id`), not the synthesized one.

- architect decided: **a JSON file, not UserDefaults.** The clip metadata belongs beside the clip
  files, the file is redirected by `Paths.support` in tests (UserDefaults would write to the test
  runner's real domain), and it can be read and repaired by hand.
- architect decided: **`choices` is sparse.** Only slots the user changed are stored, so a later
  change of defaults reaches everyone who never customised, and migration has nothing to fill in.
- architect decided: **built-ins are stored by id, not path.** The id is
  `<root key>/<path below the root without extension>`: `system/Glass`, `alert/Classic/Bell`,
  `ring/Night Owl`. A root that moves, or a file that changes extension between macOS versions,
  keeps resolving.
- **Migration.** No file: `initial(legacySound:)` sets `enabled` from the old `sound` default
  (`nil` means on) and the file is written at once, so this runs exactly once. The old key is
  left in UserDefaults; `Prefs.sound` and its registered default are deleted.
- **Bad files.** Unparseable, or `version` greater than `currentVersion`: the file is renamed to
  `sound-settings.unreadable-<unix time>.json` and settings start from `initial`. Unknown keys
  are ignored; a missing key takes its default; an unknown choice `kind` reads as "not set".
  Clip files are never deleted except by the user's Delete.
- **Defaults** (architect decided; all from `/System/Library/Sounds`, the one public path):

  | | needs you | finished | error |
  |---|---|---|---|
  | claude | Glass | Tink | Basso |
  | codex | Ping | Pop | Sosumi |
  | other | Submarine | Bottle | Funk |

  Claude keeps today's two sounds. Master volume defaults to 0.35 and `finished` plays at 0.6 of
  it, so finished is the quiet one (decision 10).

### 3.4 Tones and playback (`SoundLibrary.swift`, `SoundPlayer.swift`)

**Enumeration.**

```swift
struct ToneRoot { let key: String; let title: String; let url: URL }
struct Tone: Identifiable, Equatable {
    let id: String; let name: String; let group: String; let url: URL }
struct SoundLibrary {
    static let systemRoots: [ToneRoot]     // system, alert, ring (paths in the brief)
    init(roots: [ToneRoot] = systemRoots)  // walks each root recursively, once
    let sections: [(root: ToneRoot, tones: [Tone])]   // roots that are missing or empty are absent
    func tone(_ id: String) -> Tone?
    static func displayName(stem: String) -> String   // drops "-EncoreInfinitum", "-" -> " "
}
```

Extensions accepted: `aiff`, `aif`, `caf`, `m4r`, `m4a`, `wav`. Sorted by group, then name,
case-insensitively. Section titles: "Classic" (system), "Alert tones", "Ringtones". Nothing is
copied out of the private framework and no path is assumed to exist.

**Resolution** (pure):

```swift
enum SoundResolver {
    static func url(for c: SoundChoice, settings: SoundSettings, library: SoundLibrary,
                    clipsDir: URL, exists: (URL) -> Bool) -> URL?
    static func resolve(bucket: String, moment: SoundMoment, ...) -> URL?
}
```

`.none` is silence. A built-in whose id is not in the library, or a clip whose metadata or file
is gone, falls back to the default for that slot; if the default is missing too, to the first
tone of the first section; if there are no tones at all, to silence. Resolution never rewrites
settings; the settings row shows "Missing, using default".

**Player.**

```swift
struct PlayRequest: Equatable {
    var url: URL; var volume: Float
    var start: TimeInterval = 0; var length: TimeInterval?   // nil: whole file, up to the cap
    var fadeIn: TimeInterval = 0; var fadeOut: TimeInterval = 0
}
protocol SoundOutput: AnyObject {
    func play(_ r: PlayRequest) -> TimeInterval   // seconds it will sound
    func stop()
}
struct SoundGate {     // pure
    mutating func admit(bucket: String, moment: SoundMoment, at t: TimeInterval) -> Bool
    mutating func started(bucket: String, moment: SoundMoment, at t: TimeInterval,
                          lasting: TimeInterval)
}
final class SoundPlayer {
    static let maxDuration: TimeInterval = 3.0, tailFade: TimeInterval = 0.25
    init(store: SoundSettingsStore, library: SoundLibrary, output: SoundOutput = AVSoundOutput(),
         now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime })
    func play(agent: String, moment: SoundMoment)
    func preview(_ c: SoundChoice, as moment: SoundMoment)          // settings; skips the gate
    func preview(file: URL, spec: ClipSpec, as moment: SoundMoment) // clip editor
    func stopPreview()
    func warmUp()
}
```

- architect decided: **`AVAudioPlayer`, not `NSSound`.** It can start part-way into a file, fade
  (`setVolume(_:fadeDuration:)`) and stop on a schedule; the cap, the clip editor's preview and
  the replace rule all need that.
- architect decided: **a new player per sound; no cache of prepared players.** A player made at
  play time uses whatever the default output device is at that moment, so switching to
  headphones needs no Core Audio listener and no stale state. The files are tiny. "Preloading" is
  one `warmUp()` at launch that builds and prepares (never plays) one player, which pays the
  framework's first-use cost. The builder measures warm `play` latency and reports it under OPEN
  if it exceeds 30 ms.
- **Output device.** The system default output, at the system volume, silent when the Mac is
  muted. Not the separate "sound effects" device: that path (`AudioServices`) has no volume,
  fade or seek.
- **Cap.** Anything longer than 3 s plays its first 3 s with a 0.25 s fade-out. That covers the
  ringtones and ten alert tones (3.2). The picker offers "Clip..." on those rows to choose a
  different 3 s.
- **Rate limiting** (`SoundGate`, pure). In order:
  1. sounds off, or the slot resolves to silence: drop;
  2. the same bucket and moment sounded less than `moment.cooldown` (10 s) ago: drop;
  3. a higher-priority moment is still sounding: drop, without stamping the cooldown;
  4. otherwise play, stopping whatever is sounding, and stamp.

  So at most one Bellhop sound plays at a time, five Claude sessions finishing together chime
  once, and needs-you is never cut off by finished. architect decided: the cooldown's **length**
  is per moment but it is **counted per agent bucket**, so Codex needing you three seconds after
  Claude is still heard, in its own voice. Counting per moment only would hide the second agent,
  which defeats decision 2.
- Effective volume is `settings.volume * moment.gain`.
- A real moment stops a settings preview. Previews ignore `enabled` and the gate.
- **Frontmost terminal.** architect decided: **the sound plays even when the session's own
  terminal or editor is frontmost.** "Frontmost" does not mean "watching": the user may be in
  another tab, window or Space of the same app, may have the Codex panel hidden, or may have
  walked away with the terminal in front, which is the case sounds exist for. Finding the real
  tab would cost an AppleScript round trip per event. The answers to chime fatigue are already
  here: finished is quiet, the cooldown is 10 s, and any slot can be set to None. Follow-up if it
  still annoys: skip `finished` only when the host app is frontmost **and** there was input in
  the last few seconds.
- Audio timings (cooldown, cap, fades, clip limits) are named constants in the sound files, not
  in `Motion`: they are not motion (architect decided).

### 3.5 Clips (`ClipMaker.swift`, `Waveform.swift`)

```swift
struct ClipSpec: Equatable {
    static let minLength = 0.3, maxLength = 3.0, maxFade = 0.5
    static let defaultLength = 1.5, defaultFade = 0.08
    var start: TimeInterval; var length: TimeInterval; var fade: TimeInterval
    func clamped(to duration: TimeInterval) -> ClipSpec
    func gain(at t: TimeInterval) -> Float     // t from the clip's start; linear in and out
}
enum ClipError: Error, Equatable {
    case protected, unreadable, noAudio, tooShort, writeFailed
    var message: String
}
enum ClipMaker {
    static func classify(readable: Bool, protected: Bool, audioTracks: Int,
                         duration: TimeInterval) -> ClipError?            // pure
    static func inspect(_ url: URL) async -> Result<TimeInterval, ClipError>
    static func export(source: URL, spec: ClipSpec, to dest: URL) throws -> TimeInterval
}
struct Waveform: Equatable {
    static let rate = 50                       // peaks per second
    let duration: TimeInterval; let peaks: [Float]   // 0...1
    static func peaks(samples: [Float], perBucket: Int) -> [Float]        // pure
    static func load(_ url: URL) async throws -> Waveform                 // off the main thread
    func columns(from: TimeInterval, span: TimeInterval, count: Int) -> [Float]
}
```

- **Clamping.** `length` to 0.3...min(3.0, duration); `start` to 0...(duration - length); `fade`
  to 0...min(0.5, length / 2). One fade value serves both ends (architect decided: one control).
- **Export** (architect decided, from 3.2): open the source with `AVAudioFile`, seek to `start`,
  read `length` seconds as float PCM, multiply each frame by `gain(at:)`, write AAC to a temporary
  `.m4a` with `AVAudioFile(forWriting:)`, then move it into place. Source sample rate is kept;
  more than two channels keeps the first two. The envelope is a pure function, so the fade is
  tested exactly, not by ear.
- **Inspection.** `AVURLAsset` loads `hasProtectedContent`, `isReadable`, `duration` and the audio
  tracks; a thrown load error is `.unreadable`; then `AVAudioFile` must open. Messages:
  - protected: "This song is DRM-protected (an Apple Music download), so Bellhop can't clip the
    file. Pick it in Apple Music or Search to clip its preview instead."
  - unreadable: "Bellhop can't read this file as audio."
  - noAudio: "This file has no audio track."
  - tooShort: "This file is shorter than 0.3 s."
- A DRM fixture cannot be made, so protection is tested through `classify` and by hand (6).
- **Waveform.** The whole file is decoded once in the background (about a second for a song)
  while the editor shows an empty track and "Reading...".

### 3.6 Apple catalog previews (`MusicPreviewSearch.swift`, `PreviewMatcher.swift`)

```swift
struct PreviewTrack: Identifiable, Equatable {
    let id: Int; let title: String; let artist: String; let album: String?
    let durationMs: Int?; let previewURL: URL; let storeURL: URL?
}
typealias HTTPFetch = (URLRequest) async throws -> (Data, URLResponse)
enum PreviewError: Error, Equatable {
    case offline, rateLimited, http(Int), badResponse, badHost, tooLarge
}
struct MusicPreviewSearch {
    init(fetch: @escaping HTTPFetch = MusicPreviewSearch.live)
    static func searchRequest(term: String, limit: Int = 25) -> URLRequest?
    static func lookupRequest(isrc: String) -> URLRequest?
    static func parse(_ data: Data) throws -> [PreviewTrack]
    static func isAllowedHost(_ url: URL) -> Bool      // https, *.apple.com or *.mzstatic.com
    func search(_ term: String) async throws -> [PreviewTrack]
    func lookup(isrc: String) async throws -> [PreviewTrack]
    func download(_ t: PreviewTrack, into dir: URL) async throws -> URL   // "<uuid>.m4a"
}
enum PreviewMatcher {
    static func normalize(_ s: String) -> String
    static func score(_ song: LibrarySong, _ t: PreviewTrack) -> Int?    // nil: not the same song
    static func best(_ song: LibrarySong, in results: [PreviewTrack]) -> PreviewTrack?
    static func match(_ song: LibrarySong, using s: MusicPreviewSearch) async throws -> PreviewTrack?
}
```

- **Requests.** `https://itunes.apple.com/search?term=<term>&media=music&entity=song&limit=25`
  and `https://itunes.apple.com/lookup?isrc=<isrc>&entity=song`, built with `URLComponents`. The
  term is trimmed, non-empty and at most 200 characters.
- **Privacy.** A request is sent only on a deliberate act: Return or the Search target in the
  Search tab, or picking one song in a library tab. Nothing is sent while typing and the library
  is never matched in bulk. The live session is `URLSessionConfiguration.ephemeral` with no
  cookie storage, no cache, a fixed `User-Agent: Bellhop` and `Accept-Language: en-us`. No
  identifiers, no `country` parameter (architect decided: it would add the user's region to
  every request; results therefore come from the US storefront). No telemetry anywhere.
- **Parsing** keeps results that have `trackId`, `trackName`, `artistName` and a `previewUrl`;
  everything else is optional; other entries are skipped; a body that is not the expected object
  is `.badResponse`. HTTP 403 and 429 are `.rateLimited`.
- **Download.** Only from an allowed host, at most 4 MB, saved under
  `FileManager.temporaryDirectory/bellhop-previews/` with an `.m4a` name (3.2), then run through
  `ClipMaker.inspect`. The 30 s file is deleted when the clip is saved or discarded and the
  folder is emptied at launch: only the trimmed clip is kept.
- **Matching a library song** (deliberate pick): if it has an ISRC, `lookup(isrc:)` and take the
  first result; otherwise, or when that returns nothing, `search("<artist> <title>")` and take
  `best`. `normalize` lowercases, folds diacritics, drops bracketed parts, anything after " - ",
  and "feat."/"ft."/"featuring" tails, maps "&" to "and", and strips punctuation. A candidate
  qualifies only if the title matches (equal, or one is a prefix of the other) and the artist
  matches (equal, or one contains the other); album equality scores +2, duration within 2 s +2,
  within 5 s +1. No qualifying candidate is "No preview available". The clip editor always shows
  the matched track and artist, so a wrong match is visible before it is saved.
- **Attribution.** Every clip made from a preview stores track, artist and the store link, and is
  labelled "Apple Music preview" wherever it appears.

### 3.7 Song libraries (`SongLibrary.swift`, `MusicLibrary.swift`)

```swift
struct LibrarySong: Identifiable, Equatable {
    let id: String; let title: String; let artist: String
    let album: String?; let durationMs: Int?; let isrc: String? }
struct LibraryPlaylist: Identifiable, Equatable { let id: String; let name: String; let count: Int }
struct LibraryPage: Equatable { var songs: [LibrarySong]; var next: String? }
struct LibraryAction: Hashable { let id: String; let label: String; let textPrompt: String? }
enum LibraryAccess: Equatable {
    case ready(LibraryAction?)            // optional secondary action, e.g. "Disconnect"
    case blocked(String, LibraryAction?)  // why, and what the user can do about it
}
protocol SongLibrary: AnyObject {
    var id: String { get }       // "appleMusic"
    var title: String { get }    // tab label
    func access() async -> LibraryAccess
    func perform(_ action: LibraryAction, text: String?) async
    func playlists() async throws -> [LibraryPlaylist]
    func songs(playlist: String?, cursor: String?) async throws -> LibraryPage   // nil: all songs
}
```

The picker's tabs are `Built-in`, `My files`, one tab per registered `SongLibrary`, then
`Search`. Libraries are registered in exactly one place, `SettingsServices.libraries()` (3.10).
The protocol keeps the page cursor, the ISRC field and the action shapes, but the UI and model
paths for paging, text prompts, the secondary link and ISRC lookup were removed because no
library used them; Spotify would rebuild them.

**Apple Music** (`MusicLibrary`, id `appleMusic`, title "Apple Music"):

```swift
struct MusicSnapshot { var songs: [LibrarySong]; var playlists: [(LibraryPlaylist, [String])] }
protocol MusicLibraryReading { func load() throws -> MusicSnapshot }
final class MusicLibrary: SongLibrary { init(reader: MusicLibraryReading = ITLibraryReader()) }
```

- `ITLibraryReader` is the only code that imports `iTunesLibrary`. It maps `allMediaItems` of
  kind song (cloud-only items included, since the audio never comes from the file) and
  `allPlaylists` that are not the primary library or a folder. Ids are persistent IDs in hex.
- It reads the library only when the Apple Music tab is opened, off the main thread, and again
  each time the tab is opened (the last result shows meanwhile).
- **Permission.** `Resources/Info.plist` gains `NSAppleMusicUsageDescription` ("Bellhop lists
  your songs so you can pick one as an alert sound. Nothing leaves your Mac until you pick a
  song."). The reader refuses to touch `ITLibrary` when the running bundle has no such key and
  reports `.blocked("Run the bundled Bellhop app to browse your library", nil)`. That protects a
  bare `.build/release/Bellhop` run from a privacy kill, and it means the test runner, which has
  no such key, can never read the real library.
- Whether a non-sandboxed, locally signed app is prompted for "Media & Apple Music" could not be
  checked without reading the real library. The code handles both: any error from
  `ITLibrary(apiVersion:)` is `.blocked("Bellhop can't read your Music library. Allow it in
  Privacy & Security > Media & Apple Music.", "Open Privacy Settings")`, whose action opens
  `x-apple.systempreferences:com.apple.preference.security?Privacy_Media`. An empty library is
  `.ready` with "No songs in your Music library". No entitlement is added: the app is not
  sandboxed. A grant is tied to the code signature, so the README's stable signing identity
  matters here as it does for Automation.

### 3.8 The settings view

**Size.** One size for every settings route: the expanded width (`Metrics.expandedWidth`, 580) by
`notch.height + SettingsLayout.height`, with `height = 480` (a constant in `SettingsTypes.swift`).
With the 12 pt ears and the shadow margins that is 664 wide and at most 38 + 480 + 56 = 574 tall,
inside the 664 x 760 panel.

- architect decided: **one fixed size.** Moving between settings pages never changes the body,
  so the text field and drag strips do not move under the pointer, and both window strategies
  see settings as one more expanded size.
- `Metrics.bodySize(.expanded, ...)` returns it when `ui.settingsOpen`; `Metrics.panelSize` takes
  the larger of the tallest list body and the settings body; the geometry test gains the settings
  case. With a fixed panel nothing else happens. With a resizing window the controller applies
  the frame through the same routine `set(_:opener:)` uses, in the same main-queue turn as the
  flag flips.
- architect decided: **`ui.settingsOpen: Bool` on `IslandUI`, not a new `IslandMode` case.** The
  mode stays `.expanded`, so the click table, the key rules, the hit region and the peek logic
  apply unchanged and their tests keep meaning what they say. The route lives in the model.

**Routes.** `main` -> `picker(slot)` -> `clip(slot)`. The header band beside the camera shows
"‹ Sounds" on the left (the Back target, up one level; from `main` it returns to the session
list) and the context on the right ("Codex · Finished"). In the session list the band gains a
gear (`gearshape`, 11 pt, 0.45, 0.9 on hover) at its right end.

**Type and chrome.** Only the hardening plan's styles: SF 13 semibold for titles, SF 12 for row
text, SF 11 semibold at 0.42 for sentence-case headers and tags, mono 10.5 for machine strings
(durations, times, file names). Rows are 30 pt with the white 0.07, radius 10 hover fill.
Selection is tinted text and a checkmark, never a filled pill. Moment tints: needs you orange,
finished cream, error coral. Transitions use `Motion`'s content in/out; no new constants.

**Main** (fits without scrolling; a test asserts it):

- "Play sounds" row, 40 pt: an On/Off target and the volume strip (a drag region). Releasing the
  strip saves and plays the Claude needs-you sound at the new volume.
- Three sections, "Claude", "Codex", "Other agents", each with three rows: tint dot, moment
  label, sound name, source tag ("Built-in", "Your file", "Apple Music preview", "None",
  "Missing, using default"), and a play glyph (its own target). The row opens the picker.
- Status line, 28 pt: "Changes save as you make them."

**Picker.** Tab row (30 pt), field row (30 pt), list (scrolls), status line (28 pt).

- The single text field serves every tab: it filters Built-in, My files and a library tab as you
  type, locally; in Search it is the term and nothing is sent until Return or the Search target.
  When a library's blocked action has a `textPrompt`, the field collects that text.
- **Built-in:** "None", "Default (<name>)", then one section per root that exists. Clicking a
  row assigns it and plays it once. Rows longer than 3 s show "Clip..." on hover. The Ringtones
  header reads "Ringtones · first 3 s".
- **My files:** "Choose a file...", then "Saved clips" with every clip from any source (name,
  origin tag, duration, "Delete" on hover). Clicking a clip assigns and plays it.
- **A library tab:** "Songs | Playlists"; songs show title and artist; a playlist opens its songs
  under a "‹ Playlists" row; "Load more" appears when a page has a `next`. Clicking a song shows
  "Finding preview..." on that row, then opens the clip editor, or leaves "No preview available"
  on the row. Blocked: the message and its action. Loading: "Reading your library...".
- **Search:** before a search, "Bellhop sends only what you type here to Apple, when you press
  Return." Results sit under "Apple Music previews"; clicking one downloads it and opens the
  clip editor. Errors appear in the status line in coral.
- architect decided: **click to hear, no hover preview.** With 150 tones under a moving pointer,
  hover preview is noise; a click both selects and plays, as System Settings does.
- Lists use `LazyVStack` (a Music library can hold tens of thousands of songs) and publish the
  scrolling area through `ListRegionKey`.

**Clip editor** (`ClipEditorView.swift`):

- Title line: the file name or "Track, Artist", the "Apple Music preview" tag and an "Open in
  Apple Music" target when it is one.
- Overview strip, 12 pt, only when the source is longer than 30 s: the whole file; dragging moves
  the 30 s viewport.
- Waveform, 96 pt: peaks for the viewport with the selected window tinted. Dragging inside the
  window moves it keeping the grab point; pressing outside centres it on the pointer. Releasing
  plays the selection.
- Readout in mono: `0:42.3 - 0:44.1 · 1.8 s`.
- Length strip (0.3-3.0 s, 0.1 steps) and Fade strip (0-0.5 s, 0.01 steps).
- "Play", and "Use for Codex · Finished": exports, adds the clip to the library, assigns it to
  the slot and returns to `main`. The clip is named from its source plus the start time.
- Errors from 3.5 replace the waveform with their message and leave only Back.

**Snapshots.** `ImageRenderer` cannot draw `ScrollView` or AppKit views, so under
`bellhopSnapshot` lists are clipped stacks and the field and strips are drawn without their AppKit
overlays. Demo data is fixed in code (a fixed tone list and a computed waveform), never read
from the machine, so shots do not vary between macOS versions.

### 3.9 Input: clicks, drags, scrolling, text, holds

**Clicks stay in the routing model.** `IslandTarget` gains `case settings(SettingsAction)`. A
settings control is `.islandTarget(.settings(...))`; `sendEvent` -> `click` -> `hit` ->
`InteractionPolicy.click` -> `perform` is unchanged in shape, and accessibility presses arrive
through `\.islandPerform` as for rows.

```swift
struct SoundSlot: Hashable { var bucket: String; var moment: SoundMoment }
enum PickerTab: Hashable { case builtin, files, library(String), search }
enum SettingsRoute: Equatable { case main, picker(SoundSlot), clip(SoundSlot) }
enum SettingsAction: Hashable {
    case open, back, toggleEnabled
    case editSlot(SoundSlot), playSlot(SoundSlot), resetSlot(SoundSlot)
    case tab(PickerTab)
    case choose(SoundChoice), clipTone(String), chooseFile, deleteClip(String)
    case librarySongs, libraryPlaylists, libraryPlaylist(String), libraryMore
    case librarySong(String), libraryAction(String)
    case submitSearch, searchResult(Int), openStore(String)
    case playDraft, saveDraft
    var inList: Bool      // true for the cases that are rows of a scrolling list
}
```

Three small rules change:

- Click table: a `.settings` target performs at any `clickCount` (Play and the row targets must
  survive fast repeated clicks) but still respects `Motion.rowClickGuard` after an open, which
  protects the gear from a click aimed at the notch.
- `hit` clips a target to `ui.listRegion` only when `target.inList`, so the gear, Back, tabs and
  buttons are hittable and rows scrolled out of a settings list are not.
- The gear is a target, not a toggle; nothing in settings closes the island.

**Scrolling** already works: `sendEvent` passes `.scrollWheel` to `super`.

**Drags and text need real AppKit events.** `sendEvent` swallows left-mouse-down, so settings
publishes **native regions**, and a mouse-down inside one is passed to `super.sendEvent`:

```swift
struct NativeRegion: Equatable {
    enum Kind { case text, drag }
    let kind: Kind; let rect: CGRect                 // island coordinate space
    static func hit(_ p: CGPoint, in regions: [NativeRegion]) -> NativeRegion?
}
struct NativeRegionsKey: PreferenceKey { ... }       // collected into ui.nativeRegions
enum DragPhase { case began, changed, ended }
struct DragStrip: NSViewRepresentable {              // transparent NSView over SwiftUI drawing
    let onDrag: (DragPhase, CGFloat) -> Void         // fraction 0...1 across its width
}
struct SearchField: NSViewRepresentable {            // borderless NSTextField, no focus ring
    @Binding var text: String; let placeholder: String
    let onSubmit: () -> Void; let onFocus: (Bool) -> Void
}
```

- architect decided: **pass-through to AppKit views, not SwiftUI gestures and not
  controller-routed drags.** The reason clicks are routed by hand is that SwiftUI gestures miss
  first-mouse clicks on this panel; an `NSView` that returns true from `acceptsFirstMouse` does
  not have that problem, and AppKit then delivers the drag's later events to the same view by
  itself. The text field needs real mouse-downs anyway (caret placement, selection), so one
  mechanism serves both. Fallback if a strip misses events on device: route `.leftMouseDragged`
  and `.leftMouseUp` through the controller to the same model methods.
- Continuous input (text, drag fractions) calls the model directly; discrete clicks are targets.
- `SearchField` handles Cmd-A/C/V/X/Z itself in `performKeyEquivalent`: an accessory app has no
  Edit menu to route them.

**Keyboard focus** (decision 6; no second focus model):

- Performing `.settings(.open)` on a hover-opened island first re-opens it as click-opened
  (`set(.expanded, opener: .click)`, idempotent), which raises the hardening plan's key flag and
  makes the panel key. From then on the island is a click-opened island in every respect.
- The field takes first responder only when it is clicked (the mouse-down passes through). Any
  other click in the island, and any route change, calls `panel.makeFirstResponder(nil)`.
- Keys while settings are open: with the field focused, key-downs go to `super.sendEvent` (the
  field editor); Return is `submitSearch`; Esc closes the island, as everywhere. Without focus,
  Esc closes and every other key is swallowed. The row keys (arrows, digits, Return on a
  highlight) are off in settings.
- **Giving focus back.** Bellhop never activates itself for typing, so the user's app stays the
  active app with its own key window and first responder intact. When the island closes, the
  hardening plan's close path hands key back (clear the flag, `orderOut`, `orderFrontRegardless`,
  with its documented fallback). This plan adds nothing to that path except the
  `makeFirstResponder(nil)` before it.

**Holds** (decision 8). `SettingsModel.holdsOpen` is true while `textFocused || dragging ||
choosingFile`:

- The 300 ms leave timer is not started, and does nothing if it fires, while `holdsOpen`. When a
  hold ends the controller calls `refreshPointer()`, and if the pointer is outside the body the
  leave timer starts then.
- While `dragging`, the function that sets `ignoresMouseEvents` keeps it false, so a drag that
  leaves the body is not cut off.
- While `choosingFile`, a click outside does not close the island either: the chooser is outside.
- A click outside and Esc still close a focused or dragging island at once.

**Closing keeps your place.** architect decided: closing the island stops any preview and drops
keyboard focus, but the model keeps its route and clip draft in memory; the gear returns to
them. With a 300 ms leave-close, a settings surface that forgot a half-made clip whenever the
pointer strayed would be unusable. In-flight matching, downloads and exports finish in the
background. Nothing survives a relaunch.

### 3.10 Model and window services (`SettingsModel.swift`, `SettingsServices.swift`)

`SettingsModel` (`@Observable`) owns all settings state and is injected into the view tree as an
optional environment value, so snapshots pass a demo model and the live app the real one.

```swift
enum SettingsEffect: Equatable { case setOpen(Bool), chooseFile, openURL(URL), holdChanged }
@Observable final class SettingsModel {
    init(store: SoundSettingsStore, tones: SoundLibrary, player: SoundPreviewing,
         search: MusicPreviewSearch, libraries: [SongLibrary], clips: ClipWork = .live,
         effect: @escaping (SettingsEffect) -> Void)
    private(set) var route: SettingsRoute?           // nil: session list showing
    var holdsOpen: Bool { get }
    func perform(_ a: SettingsAction)
    func islandClosed()
    func fileChosen(_ url: URL?)
    func setQuery(_ s: String); func setTextFocused(_ on: Bool)
    func dragVolume(_ p: DragPhase, _ f: CGFloat); func dragWindow(_ p: DragPhase, _ f: CGFloat)
    func dragOverview(_ p: DragPhase, _ f: CGFloat)
    func dragLength(_ p: DragPhase, _ f: CGFloat); func dragFade(_ p: DragPhase, _ f: CGFloat)
}
```

`SoundPreviewing` is the two `preview` methods and `stopPreview` of `SoundPlayer`; `ClipWork` is
`inspect`, `export` and `Waveform.load` as closures. With those, a fake fetch and a fake library,
every flow is tested without audio, network or AppKit. Row text and layout numbers come from pure
functions (`SettingsRows`, `SettingsMetrics`) in the same file so views stay thin.

`SettingsServices` holds the few things that need AppKit:

- `static func libraries() -> [SongLibrary]`: **the registration point.** Day 1 returns
  `[MusicLibrary()]`.
- `chooseFile(above:completion:)`: records `NSWorkspace.shared.frontmostApplication`, calls
  `NSApp.activate()` (the one place Bellhop activates itself: the chooser needs a real key
  window to type in), presents `NSOpenPanel` with `begin` (not `runModal`, so the island and
  hook events keep running), `allowedContentTypes = [.audio]`, one file, and a window level one
  above the island's so the island cannot cover it. On completion it calls
  `NSApp.yieldActivation(to:)` and `activate()` on the recorded app, then reports the URL. The
  island stays open on the clip editor and takes key again the next time it is clicked.
- `open(_ url: URL)`: `https` on `*.apple.com` only, or the privacy-settings URL; anything else
  is ignored. Opening it takes the user to another app, which closes the island like any click
  outside.

### 3.11 Hook points in files the hardening plan wrote

Everything else is new files.

| File | Change |
|---|---|
| `Targets.swift` | `case settings(SettingsAction)`; `var inList: Bool` on `IslandTarget` |
| `InteractionPolicy.swift` | the click-table rule in 3.9 |
| `IslandView.swift` | `IslandUI.settingsOpen`, `IslandUI.nativeRegions`; the `Metrics.bodySize` and `panelSize` cases for settings; collect `NativeRegionsKey`; the gear in the header band; the expanded content shows `SettingsView` when `ui.settingsOpen` |
| `IslandController.swift` | create the store, tone library and player in `show()` and warm up; replace `if Prefs.sound { Chime.play(...) }` with `if let m = SoundMoment(phase: s.phase, from: old) { sounds.play(agent: s.agent, moment: m) }`; delete `Chime` and `Prefs.sound`; the menu item becomes "Play Sounds", bound to `settings.enabled`; `perform(.settings(a))` forwards to the model; `hit` clips by `inList`; settings effects; the holds; native-region pass-through and first-responder handling in `sendEvent`; the settings key rule; `ui.settingsOpen = false` and `model.islandClosed()` on every close |
| `App.swift` | drop `"sound": true` from the registered defaults |
| `Snapshot.swift` | five settings shots |
| `Resources/Info.plist` | `NSAppleMusicUsageDescription` |
| `README.md` | a "Sounds" section (below) |

README "Sounds": the agent by moment grid and defaults; the sources; where clips live; exactly
what is sent to Apple and when; that Apple offers previews to promote its store and that keeping
a trimmed clip as a personal alert sound is outside what its terms describe, so this is for
personal use; that the alert tones and ringtones are read from a private framework path that a
macOS update can move, in which case they disappear from the list; that DRM-protected downloads
cannot be clipped; the Music library permission; mute from the right-click menu.

## 4. Interfaces between packages

| Provider | Contract | Consumer |
|---|---|---|
| SP1 | everything in 3.3 and 3.4; `SoundSlot`, `PickerTab`, `SettingsRoute`, `SettingsAction` (3.9); `SettingsLayout.height` (3.8) | SP5, SP6, SP7, SP8 |
| SP2 | `ClipSpec`, `ClipError`, `ClipMaker`, `Waveform` (3.5) | SP6, SP7 |
| SP3 | `PreviewTrack`, `MusicPreviewSearch`, `PreviewMatcher` (3.6); `SongLibrary` and its types, `MusicLibrary` (3.7) | SP6, SP8 |
| SP4 | `NativeRegion`, `NativeRegionsKey`, `.nativeRegion(_:)`, `DragPhase`, `DragStrip`, `SearchField` (3.9) | SP5, SP6, SP7 |
| SP5 | `IslandTarget.settings`, `inList`; `ui.settingsOpen`, `ui.nativeRegions`; `Metrics` sized for settings; the controller's `settingsAction: ((SettingsAction) -> Void)?`, nil until SP8 sets it; sounds playing from settings defaults | SP7, SP8 |
| SP6 | `SettingsModel`, `SettingsEffect`, `SoundPreviewing`, `ClipWork`, `SettingsRows`, `SettingsMetrics`, the environment key, `SettingsModel.demo(route:)` | SP7, SP8 |

SP1-SP4 depend on none of each other's types, so each compiles alone on the post-hardening tree.

## 5. Work packages

Execution notes (architect decided), as in the hardening plan: private copies of the tree per
builder; Swift Testing (`@Test(arguments:)`, `#require`, `#expect`); suites that touch
`Paths.support` start with `init() { _ = TestEnv.support }`; "zero warnings" only after
`swift package clean`. In addition, **no test may play audio, make a network request, present a
panel, open a URL, read the real Music library, or write outside the test support directory and
the system temp directory.**

Every package's acceptance is: `scripts/test.sh unit` green, and
`swift package clean && swift build -c release 2>&1 | grep -c "warning:"` prints `0`. Extra
acceptance is listed per package. Each builder reports line coverage of the pure files it owns
(target 85 %); AppKit and SwiftUI view code is verified by snapshot and section 6.

| Wave | Packages | Starts when |
|---|---|---|
| S1 | SP1, SP2, SP3, SP4 (four builders) | hardening plan gates green |
| S2 | SP5, SP6 (two builders) | S1 staged |
| S3 | SP7, SP8 (two builders) | S2 staged |

### Wave S1 (new files only)

#### SP1 - Sound core: settings, tones, player

- **Owns:** `Sources/Bellhop/SoundSettings.swift`, `SoundLibrary.swift`, `SoundPlayer.swift`,
  `SettingsTypes.swift`; `Tests/BellhopTests/SoundSettingsTests.swift`, `SoundLibraryTests.swift`,
  `SoundPlayerTests.swift`.
- **Spec:** 3.3, 3.4, and in `SettingsTypes.swift` the four types at the top of 3.9 exactly as
  written plus `enum SettingsLayout { static let height: CGFloat = 480 }`.
- **Tests:**
  - Round trip: every `SoundChoice` case, clips with each origin kind, sparse `choices`; the
    encoded JSON has the documented shape.
  - Migration: no file with legacy `true`, `false` and `nil`; the file exists afterwards and a
    second load ignores the legacy value.
  - Bad files: garbage, an empty file, `version` 2, an unknown choice kind, missing keys; the
    unreadable file is renamed, not deleted.
  - `set` to `nil` removes the entry; `removeClip` resets every slot that used it and no other.
  - Defaults: nine slots, all distinct within a moment across buckets; `bucket("gemini")` is
    `other`.
  - `SoundMoment(phase:from:)`: every phase pair that is notable, and those that are not.
  - Enumeration on temp roots: nested folders, each accepted extension, a `.txt` ignored, a
    missing root absent, an empty root absent, stable ids, `displayName` cases. One test over the
    real system roots, skipped where a root is absent, asserts every tone found opens in
    `AVAudioPlayer` (prepare only).
  - Resolution: none; a present built-in; a missing built-in falls to the default; a missing
    default falls to the first tone; no tones gives nil; a clip with file and metadata; a clip
    whose file was deleted; a clip id with no metadata.
  - Gate: cooldown boundary at 9.9 s and 10.1 s; another bucket is not blocked; another moment is
    not blocked; finished is dropped while needs-you sounds and plays once it has ended;
    needs-you replaces finished; a drop by priority does not stamp the cooldown.
  - Player with a recording `SoundOutput`: off plays nothing; a `none` slot plays nothing; volume
    is master times gain; a 13 s file is requested as 3 s with the tail fade; a preview ignores
    `enabled` and the gate; a real moment stops a preview.
- **Depends on:** the hardening plan.

#### SP2 - Clips: math, export, waveform

- **Owns:** `Sources/Bellhop/ClipMaker.swift`, `Waveform.swift`;
  `Tests/BellhopTests/ClipMakerTests.swift`, `WaveformTests.swift`, `AudioFixtures.swift`
  (writes a constant-amplitude tone to the temp directory: mono and stereo, WAV).
- **Spec:** 3.5.
- **Tests:**
  - `clamped`: length below 0.3 and above 3.0; a 2 s source caps length at 2; start pushed back
    so the window fits; fade capped at half the length and at 0.5; a 0.2 s source.
  - `gain(at:)`: 0 at both ends, 0.5 at half a fade, 1 in the middle, fade 0 gives 1 everywhere.
  - Export from the fixture: duration within 10 ms of the spec; level over the first and last
    20 ms below 0.15 of the middle and the middle within 5 % of the source; mono and stereo; a
    window that starts at 1.0 s (the case the rejected export session got wrong); the output
    opens in `AVAudioPlayer`; exporting over an existing file replaces it.
  - Negative: `classify` over readable x protected x tracks x duration; `inspect` on a text file
    named `.m4a`, an empty file, a missing file and a 0.1 s tone; export to an unwritable
    directory is `.writeFailed` and leaves no partial file.
  - Waveform: `peaks` on a known ramp, on silence, on a sample count that is not a multiple of
    the bucket; `load` on the fixture gives `duration * rate` peaks near the tone's amplitude;
    `columns` for a viewport at the start, the end and past the end.
- **Depends on:** the hardening plan.

#### SP3 - Apple sources: preview search, matcher, Music library

- **Owns:** `Sources/Bellhop/MusicPreviewSearch.swift`, `PreviewMatcher.swift`,
  `SongLibrary.swift`, `MusicLibrary.swift`, `Resources/Info.plist`;
  `Tests/BellhopTests/MusicPreviewSearchTests.swift`, `PreviewMatcherTests.swift`,
  `MusicLibraryTests.swift`, `PreviewFixtures.swift` (iTunes response JSON as string literals,
  written from the documented response shape; no test resources, so `Package.swift` is untouched).
- **Spec:** 3.6, 3.7. The live `HTTPFetch` is constructed only by the default argument and is
  never reached from a test.
- **Tests:**
  - Requests: the exact search URL for a plain term, a term with spaces, `&`, `+`, quotes and
    non-ASCII; an empty and a 201-character term give nil; the lookup URL; the query has only the
    documented items; the headers are the two fixed ones.
  - Parsing: a three-song fixture; an entry without `previewUrl` skipped; a non-song wrapper
    skipped; `resultCount` 0; truncated JSON and a JSON array are `.badResponse`.
  - Fetch through a fake: 200, 403 and 429 (`.rateLimited`), 500, a thrown offline error.
  - Download through a fake: bytes land under an `.m4a` name; an `http` URL and a foreign host
    are `.badHost` with no request made; a 5 MB body is `.tooLarge` and leaves no file.
  - Matcher: `normalize` cases (case, diacritics, brackets, " - Remastered 2011", "feat.", "&");
    exact match; remaster suffix; wrong artist rejected; cover by another artist rejected; album
    and duration break a tie; ISRC lookup wins and skips the search; an empty lookup falls back
    to the search; nothing qualifying is nil; the search term sent is "<artist> <title>".
  - Music library with a fake reader: songs and playlists map; the primary library and folders
    are left out; a playlist's songs keep their order; a throwing reader is `.blocked` with the
    privacy action; an empty library is `.ready`; `ITLibraryReader` under the test runner (no
    usage key) reports the "run the bundled app" block and reads nothing.
- **Acceptance (extra):** `plutil -lint Resources/Info.plist` passes.
- **Depends on:** the hardening plan.

#### SP4 - Native input views

- **Owns:** `Sources/Bellhop/NativeInput.swift`; `Tests/BellhopTests/NativeInputTests.swift`.
- **Spec:** the native-region block of 3.9. `DragStrip`'s view returns true from
  `acceptsFirstMouse` and reports `began` on mouse-down, `changed` on drag, `ended` on mouse-up,
  with the fraction clamped to 0...1. `SearchField` is a borderless, backgroundless
  `NSTextField` with no focus ring; it reports focus through `onFocus` and maps the five edit
  shortcuts.
- **Tests:** `NativeRegion.hit` inside, on the edge, outside, with overlapping regions (smallest
  wins) and with none; the fraction for x below 0, inside, beyond the width and for zero width;
  the shortcut table for A, C, V, X, Z with Command, the same letters without it, and another
  letter with it.
- **Depends on:** the hardening plan.

### Wave S2

#### SP5 - Sound cutover and settings seams

- **Owns:** `Sources/Bellhop/IslandController.swift`, `Targets.swift`, `InteractionPolicy.swift`,
  `IslandView.swift`, `App.swift`; `Tests/BellhopTests/SettingsSeamTests.swift`.
- **Spec:** from the table in 3.11: all of `Targets.swift`, `InteractionPolicy.swift` and
  `App.swift`; in `IslandView.swift` only the two `IslandUI` fields, the `bodySize` and
  `panelSize` cases (using `SettingsLayout.height`) and the `NativeRegionsKey` collection; in
  `IslandController.swift` only the sound cutover (store, library, player, warm-up, the
  transition line, the menu item, deleting `Chime` and `Prefs.sound`), `perform(.settings)`
  forwarding to an optional `settingsAction` closure, `hit` clipping by `inList`, and
  `ui.settingsOpen = false` wherever the other open-state is cleared on close. Do not change
  anything else the hardening plan built.
- **Tests:** click table: a settings target at `clickCount` 1, 2 and 3 performs; at 0.24 s since
  open it does not, at 0.26 s it does; every existing click test still passes. `inList` for each
  target kind. Geometry: with `settingsOpen`, body plus shadow fits `panelSize` for three notch
  sizes and the no-notch pill, and the body size does not depend on the sessions or history.
- **Acceptance (extra):** `grep -n "Chime\|Prefs.sound" Sources/Bellhop/*.swift` prints nothing.
- **Depends on:** SP1 (types, player), SP4 (`NativeRegion`).

#### SP6 - Settings model

- **Owns:** `Sources/Bellhop/SettingsModel.swift`; `Tests/BellhopTests/SettingsModelTests.swift`.
- **Spec:** 3.10 and the behaviour in 3.8 and 3.9: routes and Back; assigning, resetting and
  previewing; the query's meaning per tab; library browsing and paging; song -> match -> download
  -> inspect -> clip editor; search; the draft (spec, viewport, drag semantics, save); holds;
  `islandClosed` keeping the route and draft; `SettingsRows`, `SettingsMetrics`; `demo(route:)`.
- **Tests (fakes for player, clip work, fetch and library):**
  - Navigation: open -> main; edit slot -> picker; Back at each level; open after a close
    returns to the kept route; `setOpen` effects fire once each.
  - Assigning: choose a tone, a clip, None, reset; each previews once; delete clip resets its
    slots and removes the file; a missing choice reads "Missing, using default".
  - Filter: tones and clips filter as typed with no fetch; in Search typing fetches nothing and
    `submitSearch` fetches once; an empty term fetches nothing.
  - Library: blocked shows the message and action; songs and playlists load; "Load more" appends
    using the cursor; a song with a match opens the editor with preview attribution; no match
    marks that row "No preview available" and stays in the picker; a fetch error shows in the
    status line.
  - Draft: defaults; window drag inside keeps the grab point, outside centres; overview drag
    moves the viewport and clamps; length and fade strips step and clamp; save exports, adds the
    clip with the right origin (file, preview, tone), assigns it and returns to main; an export
    failure stays in the editor with the message; a protected file shows the DRM message.
  - Holds: text focus, a drag from `began` to `ended`, and file choosing each set and clear
    `holdsOpen` and emit `holdChanged`; `fileChosen(nil)` clears it and changes nothing else.
  - `islandClosed` stops the preview and clears text focus and dragging but keeps the route.
  - Main page height from `SettingsMetrics` is at most `SettingsLayout.height`.
- **Depends on:** SP1, SP2, SP3, SP4.

### Wave S3

#### SP7 - Settings views and snapshots

- **Owns:** `Sources/Bellhop/SettingsView.swift`, `ClipEditorView.swift`, `IslandView.swift`,
  `Snapshot.swift`; `Tests/BellhopTests/SettingsViewTests.swift`.
- **Spec:** 3.8. In `IslandView.swift` only the gear in the header band and the switch to
  `SettingsView` when `ui.settingsOpen`. In `Snapshot.swift` five shots using
  `SettingsModel.demo(route:)`: `settings-main`, `settings-builtin`, `settings-library`,
  `settings-search`, `settings-clip`, named in the existing scheme.
- **Tests:** each of the five routes renders through `ImageRenderer` to a non-nil image of the
  expected size; the main page's laid-out height equals `SettingsMetrics`; every settings target
  that is a list row has `inList` true and every other one false (table over `SettingsAction`).
- **Acceptance (extra):** `.build/release/Bellhop --snapshot <scratch dir>` writes every shot
  non-empty, and the builder views the five settings shots to confirm: nothing clipped at the
  edges, sentence-case headers, mono only on durations and times, the "Apple Music preview"
  label on the search results and the clip editor, the waveform window visible.
- **Depends on:** SP5, SP6.

#### SP8 - Window services, wiring, README

- **Owns:** `Sources/Bellhop/IslandController.swift`, `SettingsServices.swift`, `README.md`;
  `Tests/BellhopTests/SettingsServicesTests.swift`.
- **Spec:** 3.10's services; from 3.11 the remaining controller rows: create the model with
  `SettingsServices.libraries()`, inject it into the hosted view's environment, set
  `settingsAction`, run effects (`setOpen` including the click-opened promotion in 3.9,
  `chooseFile`, `openURL`, `holdChanged`), the three holds, native-region pass-through and
  first-responder handling in `sendEvent`, the settings key rule, `model.islandClosed()` on
  every close. Any decision that is more than a guard is a pure static function in
  `SettingsServices.swift` with a test. README per 3.11, replacing the two chime mentions.
- **Tests:** URL allow-list: `https://music.apple.com/...` allowed; `http`, a foreign host, a
  `file:` URL and a look-alike host (`apple.com.example.org`) refused; the privacy-settings URL
  allowed. Leave-close decision as a pure function of (settings open, holds, pointer inside):
  each hold blocks it, no hold allows it, a hold ending with the pointer outside starts it.
  Pass-through decision: settings closed never passes through; a text region and a drag region
  do; a point outside every region does not.
- **Acceptance (extra):** if the app can be run (it exits when another Bellhop is running; do
  not kill the user's copy), walk section 6 items 1-9 and report each; otherwise list them under
  COULD NOT RUN.
- **Depends on:** SP5, SP6. Runs beside SP7 on disjoint files.

### After S3

The checker runs section 7. A fresh verifier takes the claims in section 6 that can be checked
without network or the real library. The reviewer gets the diff, this plan and the playbook.

## 6. Test plan

| Path | Positive | Negative | Where |
|---|---|---|---|
| Settings file | round trip, sparse choices, documented JSON | garbage, empty, newer version, unknown kind, missing keys | `SoundSettingsTests` |
| Migration from `Prefs.sound` | on, off, never set; runs once | second load ignores the legacy value | `SoundSettingsTests` |
| Tones: system, alert, ring | each root enumerated, nested folders, real tones open | missing root, empty root, non-audio file | `SoundLibraryTests` |
| Choice resolution | built-in, clip, none, default | missing built-in, deleted clip file, clip without metadata, no tones | `SoundLibraryTests` |
| Playback decisions per bucket x moment | volume, cap, replace | off, none, cooldown, lower priority | `SoundPlayerTests` |
| Clip math | clamp and envelope values | out-of-range inputs, short source | `ClipMakerTests` |
| Export | fixture tone, mono and stereo, late start | unwritable destination | `ClipMakerTests` |
| DRM and unreadable sources | `classify` readable | protected, no audio, too short, text file, empty, missing | `ClipMakerTests` |
| Waveform | ramp, fixture, viewport columns | silence, ragged length, past the end | `WaveformTests` |
| iTunes search and lookup | fixture parse, exact requests | missing fields, bad JSON, 403/429/500, offline | `MusicPreviewSearchTests` |
| Preview download | saved as `.m4a` | foreign host, `http`, too large | `MusicPreviewSearchTests` |
| Library song -> preview | ISRC, name match, tie-breaks | wrong artist, no candidate | `PreviewMatcherTests` |
| Apple Music library | songs, playlists | denied, empty, no usage key | `MusicLibraryTests` |
| Native input | region hit, fractions, shortcuts | outside, zero width, no modifier | `NativeInputTests` |
| Click routing | settings targets perform, repeat | guard after open, list clipping | `SettingsSeamTests` |
| Geometry | settings body fits the panel | independent of content | `SettingsSeamTests` |
| Settings flows: built-in, file clip, tone clip, search clip, library clip, none | each end to end with fakes | blocked library, no preview, fetch error, export error, DRM | `SettingsModelTests` |
| Holds and close | each hold; route kept on close | cancelled chooser; hold ended outside | `SettingsModelTests`, `SettingsServicesTests` |
| Rendering | five shots non-empty | - | `SettingsViewTests`, snapshot run |
| Live behaviour | manual list below | | verifier, Hunter |

Manual checklist on a locally built app. Items 10-14 need the network, the real Music library or
a DRM file, so only Hunter runs them.

1. With no settings file, trigger needs-you for a Claude and a Codex demo session: different
   sounds; finished is quieter than needs-you.
2. Five sessions finishing within a second chime once; a needs-you 3 s later still sounds.
3. Hover-open the island, click the gear: settings open, and Esc closes them (the island became
   key). Reopen and click the gear: the same page returns.
4. Click the filter field, type, then close with Esc: the next keystroke lands in the terminal
   that was in front, at the same cursor, with no click needed.
5. With the field focused, move the pointer away for two seconds: the island stays. Click
   another app: it closes.
6. Drag the volume strip and the clip window past the island's edge and release outside: the
   drag tracks to the end and the island stays open.
7. Scroll the built-in list; a row scrolled out of view cannot be clicked through the tab row.
8. "Choose a file...": the chooser appears above the island and takes typing; choosing or
   cancelling returns focus to the previous app and leaves the island on the editor or picker.
9. A ringtone plays 3 s and fades; "Clip..." on it opens the editor. Switch output to
   headphones: the next sound follows.
10. Search: nothing is sent while typing (check with the network off, then on); Return returns
    results; picking one opens the editor; the saved clip is tagged "Apple Music preview".
11. Apple Music tab: note whether macOS prompts; allow, and songs and playlists list; pick a
    song: its preview opens in the editor. Deny (or revoke in System Settings): the blocked
    message and "Open Privacy Settings" appear.
12. A song with no catalog match shows "No preview available".
13. Choose an Apple Music download (DRM) in "Choose a file...": the DRM message appears.
14. One song with an ISRC through `lookup?isrc=` (only reachable from tests and Phase 2 today):
    confirm by hand that the endpoint returns it, with `curl`.

## 7. Final gates

```
cd /Users/hunter/Projects/bellhop
swift package clean
swift build -c release 2>&1 | tee "$SCRATCH/build.log"; ! grep -q "warning:" "$SCRATCH/build.log"
scripts/test.sh
.build/release/Bellhop --snapshot "$SCRATCH/snaps-sound" && ls -l "$SCRATCH/snaps-sound"
plutil -lint Resources/Info.plist
! grep -n "Chime\|Prefs.sound" Sources/Bellhop/*.swift
```

`$SCRATCH` is the session scratchpad. Nothing from these commands enters the tree.

## 8. Risks and open decisions

| # | Item | Status |
|---|---|---|
| 1 | Apple's terms offer previews to promote store content. Downloading one and keeping a trimmed clip as an alert sound is outside what they describe. The plan labels and links every such clip, keeps only the trimmed clip, and says so in the README. | **needs Hunter**: confirm the two preview sources stay enabled in builds you share publicly, not only on your own Mac |
| 2 | A library song often has a DRM-free file on disk (a purchase or a rip). Clipping that file would give the whole song to choose from and send nothing to Apple. The lead's rule is "always the preview". | **needs Hunter**: keep "always the preview", or use the local file when it is not protected. The plan builds the former |
| 3 | Checklist items 10-14 need the network, the real Music library, a privacy prompt and a DRM file. No builder may do these. | **needs Hunter**: run them once after handoff |
| 4 | Whether `ITLibrary` prompts for "Media & Apple Music" in a non-sandboxed, locally signed app is unverified. | architect decided: usage string added, every failure is a blocked state with a way out, and no read without the usage key; item 11 settles it |
| 5 | The alert tones and ringtones sit in a private framework whose path or formats can change with macOS. | architect decided: enumerate at run time, show only what exists, store ids not paths, all defaults come from `/System/Library/Sounds`; a tone that vanishes falls back to the slot's default |
| 6 | The iTunes responses could not be fetched while planning; fixtures are written from the documented shape, and `lookup?isrc=` is undocumented. | architect decided: tolerant parser; ISRC is only a first try with the name search behind it; items 10 and 14 |
| 7 | Handing key back when a click-opened island closes is the hardening plan's unverified risk 20; settings make it matter more, because the user has just been typing. | architect decided: use that mechanism and its fallback unchanged; item 4 |
| 8 | AppKit views inside the routed panel (drag strips, text field) rely on pass-through mouse-downs reaching them on a panel whose `ignoresMouseEvents` is toggled. | architect decided: pass-through, with `ignoresMouseEvents` held false during a drag; fallback is controller-routed drags; item 6 |
| 9 | `NSApp.activate()` for the file chooser is cooperative on macOS 14+ and may be refused; `NSOpenPanel` may ignore a raised window level. | architect decided: the request follows a click on our panel, which normally qualifies; if either fails, item 8 shows it and the fallback is to close the island while the chooser is up and reopen it on the editor |
| 10 | Cooldown is counted per agent bucket, not per moment alone. | architect decided (3.4): otherwise a second agent is silenced |
| 11 | The sound plays even when the session's terminal is frontmost. | architect decided (3.4); revisit with the input-recency rule if it annoys |
| 12 | Default sounds per agent are a matter of taste. | architect decided: the table in 3.3; one function to change |
| 13 | Search results come from the US storefront because no `country` is sent. Songs sold only elsewhere will not match. | architect decided: privacy first; add an opt-in region later if needed |
| 14 | Clips from songs are mastered far louder than system tones. | architect decided: no normalisation in this plan; the preview plays at the real level so it is heard before saving |
| 15 | Focus and Do Not Disturb are not respected. | architect decided: no public API; "Play Sounds" in the right-click menu is the mute |
| 16 | Closing the island keeps the settings route and draft until relaunch. | architect decided (3.9) |
| 17 | A wrong name match gives the wrong song's preview. | architect decided: strict title and artist rule; the editor shows what was matched before saving |
| 18 | Decoding a very long file (an hour) for the waveform takes several seconds. | architect decided: background decode with "Reading..."; no length limit |
| 19 | Sources above 48 kHz or with unusual layouts may fail to encode. | architect decided: `.writeFailed` with a message; resampling is a follow-up |
| 20 | Settings file and clip metadata can drift (a corrupt file orphans clips on disk). | architect decided: clip files are never garbage-collected automatically |
| 21 | `Tink` rises from 0.25 to 0.35 x 0.6 = 0.21 and `Glass` falls from 0.4 to 0.35. | architect decided: follows decision 10 |
| 22 | The exact names of the hardening plan's key flag, leave timer and `ignoresMouseEvents` function are not final. | architect decided: 3.1; a missing concept returns to the architect |

## 9. Phase 2: Spotify (not built now)

Nothing here is in a day-1 package or gate. The user's setup steps are in `docs/TODO.md`.

**What it is.** A second library tab. The user browses liked songs and playlists; picking a song
runs the same match -> preview -> clip editor path as Apple Music. Spotify never supplies audio.

**Registration is one line.** `SpotifyLibrary` is appended in `SettingsServices.libraries()`.
`SongLibrary` keeps the page cursor, `LibrarySong.isrc` and the action shapes, but the UI and
model paths for the text action (the client ID), paging ("Load more"), the secondary action
("Disconnect") and `PreviewMatcher`'s ISRC lookup were removed; Spotify rebuilds them.

**Packages (two builders in parallel, then the one-line registration and README):**

- `SpotifyAuth.swift` and `SpotifyAuthTests.swift`: Authorization Code with PKCE, no client
  secret. Verifier and `state` from `SecRandomCopyBytes`; challenge is base64url SHA-256
  (CryptoKit). Scopes `user-library-read playlist-read-private` only. Redirect
  `http://127.0.0.1:43821/callback` (the port in `docs/TODO.md`, unchanged; architect decided: a
  fixed port, because an exact registered redirect is certain to be accepted). A one-shot
  listener bound to `127.0.0.1` only, alive for at most five minutes, that accepts only
  `GET /callback` with the matching `state` and answers with a plain "You can close this tab".
  Tokens (access, refresh, expiry) are one generic-password item in the login Keychain, service
  `dev.bellhop.spotify`; never in a file, a default or a log. Refresh on expiry, storing the
  rotated refresh token. "Disconnect" deletes the item. A port in use and a denied consent are
  blocked states. Tests use a fake token endpoint, an injected Keychain service name that is
  deleted afterwards, and the listener on an ephemeral test port.
- `SpotifyClient.swift` and `SpotifyClientTests.swift`: `GET /v1/me/tracks`,
  `GET /v1/me/playlists` and, to list a playlist's songs, `GET /v1/playlists/{id}/tracks`, paged
  by `next`; 401 refreshes once; 429 honours `Retry-After`; 403 explains development-mode
  allow-listing. `SpotifyLibrary` adapts it to `SongLibrary`. Fixtures and a fake fetch only.
- The client ID is read from the `spotifyClientID` default (as `docs/TODO.md` sets it) and can be
  typed into the tab's blocked state; none is compiled in. README: each user registers their own
  app and why.

**Phase 2 risks.**

| Item | Status |
|---|---|
| The Spotify client ID and the redirect registration | **needs Hunter** (Phase 2 only; steps in `docs/TODO.md`) |
| Spotify has been narrowing the Web API for development-mode apps (previews went in 2024); track fields such as the ISRC and the playlist-items endpoint must be re-checked when this is built | architect decided: the name match never depends on the ISRC; verify against the live API at build time |
| Keychain items are bound to the code signature; an ad-hoc rebuild prompts again | architect decided: the README's stable signing identity |
| A listener on a fixed port can collide with another program | architect decided: report it; do not fall back to a random port that is not registered |

## Hunter's decisions (2026-12-05)

- **Apple Music preview clips in public builds:** on. Each preview-based clip stores and shows the track, the artist and a "Listen on Apple Music" link. One setting turns the preview sources off entirely.
- **A library song that has a DRM-free local file:** clip the local file. Fall back to the Apple preview only when there's no readable DRM-free file.
