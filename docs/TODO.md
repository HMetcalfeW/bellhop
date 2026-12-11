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
- Restore the library seams Spotify needs: the text-prompt action (Client ID entry), the
  secondary Disconnect link, "Load more" paging and ISRC preview matching. They were removed
  because no library used them; they can be restored from the dead-code cleanup commit on
  `refactor/dead-code`.

## Phone relay replies

Phone alerts use ntfy. See [Phone alerts in the README](../README.md#phone-alerts) for setup
and [the phone relay plan](plans/bellhop-phone-relay.md) for the approval and encrypted-detail work.
