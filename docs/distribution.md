# Distribution and releases

## What a release contains

| Asset | |
|---|---|
| `SessionDrop-<version>.dmg` | the app, signed with Developer ID (PRICEX LTD EOOD, Team ID `UQK5BS5U9A`), hardened runtime, notarized and stapled |
| `sessiondrop-linux-amd64`, `sessiondrop-linux-arm64`, `sessiondrop-darwin-arm64` | the helper for agent machines (the macOS one is Developer ID signed) |
| `SHA256SUMS` | checksums of all four |

`appcast.xml` in the repository root is the Sparkle feed. Each item points to the DMG of a release and carries its EdDSA signature.

## How a release is made

Releases are built on the maintainer's Mac, never in CI. CI holds no signing keys. The certificate, the notary key and the Sparkle key live only on that Mac.

```sh
scripts/release/release-via-gui-session.sh 0.2.0            # from an ssh/agent shell: runs in the logged-in GUI session
scripts/release/release.sh 0.2.0                            # from Terminal on the Mac
DRY_RUN=1 scripts/release/release.sh 0.2.0                  # print every step
SKIP_NOTARIZE=1 scripts/release/release.sh 0.2.0            # local DMG, cannot be published
PUBLISH=1 scripts/release/release-via-gui-session.sh 0.2.0  # build, then publish
```

`release.sh` runs these steps:

1. Build the helpers. The darwin one is signed with Developer ID.
2. `xcodegen`, then `xcodebuild archive`, then export with Developer ID.
3. Check:
   - the code signature (deep, strict), the Team ID, hardened runtime, the secure timestamp and arm64;
   - that `SUPublicEDKey` equals `mac/sparkle-public-key.txt`.
4. Make a DMG with an Applications link and sign it.
5. Notarize with `notarytool` (App Store Connect API key), then `stapler staple`, then `spctl`.
6. Sign the DMG with `sign_update`, add an appcast item and write `SHA256SUMS`.
7. With `PUBLISH=1`, `publish.sh` creates the GitHub release with the four assets and commits `appcast.xml`.

`publish.sh` refuses to run with the placeholder Sparkle key or a `SKIP_NOTARIZE` build.

After publishing, `.github/workflows/release.yml` downloads the assets as a user would and checks them:
- the checksums;
- the code signature and Team ID;
- notarization;
- the app and helper versions;
- the Sparkle key;
- the release helpers' empty test guard.

## Keys

| Key | Where | Used for |
|---|---|---|
| Developer ID Application certificate | login keychain of the release Mac | `codesign` |
| App Store Connect API key | `~/.config/sessiondrop-release/notary.env` (or `$NOTARY_ENV`) on the release Mac | `notarytool` |
| Sparkle EdDSA private key | login keychain (account `sessiondrop`) and `~/.config/sessiondrop-release/sparkle_ed25519.key` (0600), backed up by hand in a password manager | `sign_update` |
| Sparkle EdDSA public key | `mac/sparkle-public-key.txt`, built into the app | verifying updates |

If the Sparkle private key is lost, installed copies cannot verify new updates. Sparkle allows rotating the EdDSA key only together with an unchanged Developer ID certificate. Keep the backup.

## Homebrew

The cask lives in [escapeboy/homebrew-tap](https://github.com/escapeboy/homebrew-tap) (`Casks/sessiondrop.rb`). Update `version` and `sha256` from `SHA256SUMS` after each release. The cask sets `auto_updates true`, because the app updates itself with Sparkle.

## Building without signing

`scripts/bundle-app.sh <version> <dir>` makes an ad-hoc signed app, zip and DMG with the updater off. CI and local testing use it. Install such a build with `SESSIONDROP_ALLOW_ADHOC=1 SESSIONDROP_FROM_DIR=<dir> scripts/install-mac.sh`.
