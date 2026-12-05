# Bellhop

A Dynamic-Island-style home for your coding agents, living in the MacBook notch.
Agents ring; Bellhop shows you who's working, whose turn it is, and what they're
asking. Click a session to jump straight to its terminal tab.

![expanded](docs/screens/3-expanded.png)

## States

Each state gets one textured gradient (after Damir Sokolovsky's *textured gradients* set),
so you can read the notch at a glance even in peripheral vision:

| State      | Palette     | Texture     | Meaning                                         |
|------------|-------------|-------------|-------------------------------------------------|
| needs you  | Kyoto dusk  | digits      | a question, a permission prompt, a plan to approve |
| your turn  | Moon haze   | film grain  | the agent finished; waiting for your next prompt |
| working    | Indigo hour | hatching    | thinking or running tools                        |
| ready      | Cedar smoke | flow lines  | session open, nothing asked yet                  |
| error      | Ember       | hatching    | the turn failed (API error, etc.)                |

- **Collapsed**: wings either side of the notch: up to three session swatches on the
  left, the count that needs you (pulsing orange) or a working bar on the right.
- **Peek**: when a session needs you or finishes, the island drops down for a few
  seconds with a chime (right-click to turn chimes off).
- **Expanded**: click the notch. Questions show their options; permission prompts
  show the exact command.

## Install

Requires macOS 14+ and the Xcode Command Line Tools (full Xcode not needed).

```sh
scripts/build.sh install                                   # builds, copies to ~/Applications, launches
~/Applications/Bellhop.app/Contents/MacOS/bellhop-hook install   # adds hooks to ~/.claude/settings.json
```

The hook installer backs up `settings.json` first and only touches its own entries.
`bellhop-hook uninstall` removes them; `bellhop-hook status` checks them. You can also
install from the island itself (click it with no sessions, or right-click → Install).
Claude Code sessions that were already running need a restart to pick up the hooks.

### Stable code signing (recommended)

Bellhop drives Terminal.app via AppleScript, so macOS asks for Automation permission.
Ad-hoc signed builds get a new identity on every rebuild, so that permission can be
re-asked or silently lost. Create a local signing identity once:

    scripts/make-signing-identity.sh

This makes a self-signed "Bellhop Local Signing" certificate in a dedicated keychain
(`~/Library/Keychains/bellhop-signing.keychain-db`), adds it to your keychain search list,
and trusts it for code signing only (user domain; nothing in the System keychain).
`scripts/build.sh` then signs with it automatically and falls back to ad-hoc if it's missing.
`codesign -d -r- build/Bellhop.app` should show `certificate leaf = H"..."` instead of `cdhash`.
Undo everything with `scripts/make-signing-identity.sh --remove`.

Right-click the island for: hooks, chimes, Open at Login, Quit.

## How it works

```
claude ──hook──▶ bellhop-hook ──unix socket──▶ Bellhop.app ──▶ notch UI
                     │                              ▲
                     └── ~/Library/Application Support/Bellhop/sessions/<id>.json
```

- `bellhop-hook` (7 ms, never prints, always exits 0) is registered for `SessionStart`,
  `UserPromptSubmit`, `PreToolUse`, `PostToolUse`, `PostToolUseFailure`,
  `PermissionRequest`, `Notification`, `Stop`, `StopFailure`, `Interrupt`, `SessionEnd`.
  It adds the agent's pid, tty and terminal identity, strips tool output, and sends it.
- It also spools the latest event per session, so Bellhop restores state when it
  starts after your agents did. Sessions whose process exits are dropped automatically.
- **Jump**: Terminal.app and iTerm2 select the exact tab by tty (macOS asks once for
  Automation permission). VS Code / Cursor / Zed focus the window for the repo. tmux,
  WezTerm and kitty panes are selected through their CLIs; anything else is activated.

## Develop

```sh
swift build                                 # debug build
scripts/demo.sh                             # fake four sessions in every state
scripts/demo.sh clear
.build/release/Bellhop --snapshot docs/screens   # render every state to PNG
```

`Sources/Bellhop/Theme.swift` holds the palettes and texture renderers;
`IslandView.swift` the layout; `Session.swift` the hook → state rules.

## Known limits

- After you approve a permission prompt, the session stays "needs you" until that
  tool finishes; Claude Code sends no event at the moment of approval.
- Without the local signing identity, macOS may re-ask for Automation permission after a rebuild.
- Only Claude Code reports in today. Other agents can join by sending the same
  envelope to the socket (see `Sources/BellhopHook/main.swift`).

## License

MIT. See [LICENSE](LICENSE).
