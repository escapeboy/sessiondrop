#!/usr/bin/env bash
#
# Create (once) or show the Sparkle EdDSA key pair for SessionDrop, keychain account `sessiondrop`.
# Run it in Terminal in the GUI session on the release Mac: the private key goes to the login keychain,
# which an agent's Background session cannot reach.
#
#   scripts/release/sparkle-keys.sh
#
# Prints the public key. Put it in mac/sparkle-public-key.txt: release.sh builds that one into
# SUPublicEDKey and refuses any other key. The private key is also exported once to
# ~/.config/sessiondrop-release/sparkle_ed25519.key (mode 600), the file release.sh signs with so that an
# unattended run needs no keychain dialog. Back that file up to 1Password "AI Agent" as
# "SessionDrop Sparkle EdDSA" by hand. This script never prints the private key.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
MAC="$ROOT/mac"
DERIVED="$MAC/.build/DerivedData"
BIN="$DERIVED/SourcePackages/artifacts/sparkle/Sparkle/bin"
KEY_FILE="${SPARKLE_KEY_FILE:-$HOME/.config/sessiondrop-release/sparkle_ed25519.key}"

if [ ! -x "$BIN/generate_keys" ]; then
  echo "==> fetching Sparkle tools"
  (cd "$MAC" && xcodegen generate --spec project.yml --project . >/dev/null)
  xcodebuild -project "$MAC/SessionDrop.xcodeproj" -scheme SessionDrop -derivedDataPath "$DERIVED" \
    -resolvePackageDependencies >/dev/null
fi

if KEY="$("$BIN/generate_keys" --account sessiondrop -p 2>/dev/null)" && [ -n "$KEY" ]; then
  echo "==> existing key for account sessiondrop"
else
  echo "==> generating a new key pair for account sessiondrop (allow the keychain prompt)"
  "$BIN/generate_keys" --account sessiondrop >/dev/null
  KEY="$("$BIN/generate_keys" --account sessiondrop -p)"
fi

if [ ! -e "$KEY_FILE" ]; then
  echo "==> exporting the private key to $KEY_FILE"
  mkdir -p "$(dirname "$KEY_FILE")"
  chmod 700 "$(dirname "$KEY_FILE")"
  (umask 077 && "$BIN/generate_keys" --account sessiondrop -x "$KEY_FILE" >/dev/null)
  chmod 600 "$KEY_FILE"
fi
echo "SUPublicEDKey: $KEY"
