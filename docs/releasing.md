# Releasing Bellhop

Pushing a `vX.Y.Z` tag builds, signs, notarizes and publishes a release, then updates the Homebrew
tap. The run waits for the owner's approval before it can use any signing secret.

## One-time setup

1. **Developer ID certificate.** In Keychain Access, find "Developer ID Application: ...", expand it,
   select the certificate and its private key, and export both as a `.p12` with a password.
2. **Notary key.** In App Store Connect (Users and Access, Integrations), create a team API key with
   the Developer role. Download the `.p8` once, and note the key ID and the issuer ID.
3. **Tap token.** Create a fine-grained personal access token limited to `HMetcalfeW/homebrew-bellhop`
   with Contents: read and write.
4. **Tag ruleset.** In Settings, Rules, create a tag ruleset targeting `v*` that restricts
   creations, updates and deletions, and blocks force pushes, with only you (or the admin role) on
   the bypass list. A tag push runs the workflow file from the tagged commit, so this ruleset is
   what keeps a release tag off an unreviewed commit.
5. **Environment.** In the repo's Settings, Environments, create `release`. Add yourself as a
   required reviewer and restrict deployment to tags matching `v*`.
6. **Secrets.** Add each one to the `release` environment, reading the value from a file or the
   clipboard so it never appears in a terminal history or a chat:

   | Secret | Value |
   |---|---|
   | `DEVELOPER_ID_P12_BASE64` | the `.p12`, as `base64 -i cert.p12` |
   | `DEVELOPER_ID_P12_PASSWORD` | the `.p12` password |
   | `BELLHOP_DEVELOPER_ID` | the full identity name, `Developer ID Application: Name (TEAMID)` |
   | `NOTARY_API_KEY_P8_BASE64` | the `.p8`, as `base64 -i AuthKey.p8` |
   | `NOTARY_API_KEY_ID` | the key ID |
   | `NOTARY_API_ISSUER_ID` | the issuer ID |
   | `HOMEBREW_TAP_TOKEN` | the tap token |

   ```sh
   base64 -i cert.p12 | gh secret set DEVELOPER_ID_P12_BASE64 --env release --repo HMetcalfeW/bellhop
   gh secret set DEVELOPER_ID_P12_PASSWORD --env release --repo HMetcalfeW/bellhop   # prompts for the value
   ```

   Delete the `.p12` and `.p8` afterwards, or keep them in your password manager.

## Each release

1. Bump `CFBundleShortVersionString` and `CFBundleVersion` in `Resources/Info.plist` by PR, and merge it.
2. Tag the merge commit and push the tag:

   ```sh
   git fetch origin && git tag vX.Y.Z <main sha> && git push origin vX.Y.Z
   ```

3. Open the run under Actions, Release. Check that the run's commit is on `main` and is the commit
   you meant to release, then approve the deployment to `release`.

The workflow on `main` runs a guard job first, before the approval prompt and with no secrets. It
fails if the tag is not on `main`, does not match the Info.plist version, or already has a release.
A tag pushed on a branch that edits the workflow could skip that guard, so the tag ruleset (setup
step 4) and your check before approving are what stop that. The release publishes the zip and its checksum
with the install notes and the commits since the previous tag, then pushes `Casks/bellhop.rb` to the tap.

## If a run fails

- Before "Publish the GitHub release": fix the cause, delete the tag (`git push origin :vX.Y.Z`), and
  tag again.
- After the release is published but before the tap is updated: download the zip from the release
  and run `python3 scripts/update-homebrew-cask.py <zip> <tap checkout>`, then commit and push the tap by hand.
- If the run fails while uploading assets, `gh release create` can leave a draft release behind.
  Delete it (`gh release delete vX.Y.Z --repo HMetcalfeW/bellhop`) before you retry, because the
  guard refuses a tag that already has a release.
- If "Import the Developer ID certificate" fails the identity check, the runner may lack Apple's
  Developer ID G2 intermediate certificate. Export the `.p12` with the chain, or import the
  intermediate from Apple's PKI page (apple.com/certificateauthority) in that step.
- To release by hand instead, use `scripts/release.sh VERSION BUILD` as before.
