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
     not `localhost`. The port is provisional until the sound plan fixes it.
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

## Phone alerts and replies

Designed, security-reviewed and approved (2026-12-05): see `docs/plans/bellhop-phone-relay.md`.
- ntfy alerts with generic lock-screen text and encrypted details.
- Approve or deny only, from a paired, signing "Bellhop Remote" page. Off by default; away-only.
- Free text is left to Claude's Remote Control.
- iMessage is dropped.

Owner setup when it's built: enable GitHub Pages (main, `/docs`).
