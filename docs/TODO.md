# Bellhop TODO

Later work, not day-1 requirements. Each item says what it needs and who does it.

## Spotify library picking for sounds

Pick a song from your Spotify likes or playlists; Bellhop plays a short clip of
Apple's 30-second preview of the same song. Spotify itself never supplies audio:
it's DRM-protected and Spotify removed previews for new apps.

**Hunter does (once, about 5 minutes):**

1. Open https://developer.spotify.com/dashboard, log in, and choose **Create app**.
2. Fill in:
   - App name: `Bellhop`
   - Description: `Pick songs from my library for Bellhop alert sounds`
   - Redirect URI: `http://127.0.0.1:43821/callback`. Spotify needs a loopback IP,
     not `localhost`. The port is provisional.
   - Which API/SDKs: **Web API** only.
3. Save, open **Settings**, and copy the **Client ID**. You don't need the client
   secret; Bellhop uses PKCE. Don't paste the secret anywhere.
4. Under **User Management**, add the Spotify account email(s) that will use it.
   Apps in development mode only work for allow-listed users.
5. Give Bellhop the ID. A client ID isn't a secret, but it stays out of the repo:

   ```sh
   defaults write dev.bellhop.app spotifyClientID '<paste-client-id>'
   defaults read dev.bellhop.app spotifyClientID   # check
   ```

   (Once the settings UI ships: Settings › Sounds › Spotify › Client ID.)

**We build:**

- `SpotifyAuth.swift`: PKCE sign-in in the browser, a one-shot `127.0.0.1` callback
  listener, tokens in the login Keychain only, and Disconnect.
- `SpotifyClient.swift`: `/v1/me/tracks` and `/v1/me/playlists` (scopes:
  `user-library-read`, `playlist-read-private`).
- Match by ISRC to the iTunes preview, falling back to artist + title.
- README: explain that each user needs their own client ID and why.
- Restore the library seams Spotify needs: the text-prompt action (Client ID entry), the
  secondary Disconnect link, "Load more" paging and ISRC preview matching. They were removed
  because no library used them; they can be restored from the dead-code cleanup commit on
  `refactor/dead-code`.

## Phone relay replies

Phone alerts use ntfy. See [Phone alerts in the README](../README.md#phone-alerts) for setup
and [the wire protocol](remote/PROTOCOL.md) for the approval and encrypted-detail messages.

## Allow and Deny in the notch: checks on the owner's Mac

No test can show these, and each is unverified until someone has done it on a Mac with the
feature installed (Settings → Hooks → Allow and Deny in Bellhop on, then a new session). Repeat
them when Claude Code or Codex changes how its permission hooks behave.

- [ ] Claude Code: switch on, new session, a Bash request. Open the island with the hot key and
  press Command-Return at once: nothing happens. Without touching the pointer, press Down until the
  card is highlighted, wait for the buttons, press Command-Return: the command runs and the pane
  says a hook allowed it. A second request: the same with the pointer moved onto the card; with
  the pointer moved onto a session row the chord does nothing.
- [ ] Claude Code: Deny from the island; the model is told "Denied in Bellhop".
- [ ] Claude Code: answer in the terminal while the card is up; the card leaves when the tool
  finishes. **Answer in Terminal** removes a card at once and Claude Code's prompt is still there.
- [ ] Codex: the same three checks, and **Answer in Terminal** brings Codex's prompt back within a
  second.
- [ ] Hover-open and a peek: no buttons until the card is clicked. With the pointer resting on
  Allow, plain Return does nothing.
- [ ] Two sessions asking at once: one card, one stub; the stub opens the other card.
- [ ] A command with a pasted right-to-left or zero-width character shows it as a chip.
- [ ] VoiceOver: the card reads the whole command; Allow is refused in the first second; a second
  request is announced; a press of Allow works with no pointer. The hot key followed at once by
  Command-Return does nothing. Moving the VoiceOver cursor does not arm the chord until the panel
  is shown to report the cursor reliably; the press of Allow and the arrow keys are the way.
- [ ] Switch off: a new session's requests show no card.
