#!/usr/bin/env bash
#
# Run scripts/release/release.sh inside the logged-in user's GUI (Aqua) session and wait for it.
# Same approach as utro-daemon/macos/scripts/release-via-gui-session.sh.
#
#   scripts/release/release-via-gui-session.sh <version> [build]   (PUBLISH=1 and other env pass through)
#
# Why: an agent's shell runs in a launchd Background session where the login keychain is out of
# reach, so codesign fails with errSecInternalComponent and Sparkle cannot read its key. A
# Terminal window opened with `open` runs in the Aqua session, also with the screen locked as long
# as the user is logged in. The notarytool keychain profile does not work while the screen is
# locked; NOTARY_KEY_FILE / NOTARY_KEY_ID / NOTARY_ISSUER (App Store Connect API key) do, and are
# read from $NOTARY_ENV (default ~/.config/sessiondrop-release/notary.env) when present.
#
# Output: dist/release/release-<version>.log; the exit code is release.sh's.
set -euo pipefail

VERSION="${1:-}"
[ -n "$VERSION" ] || { echo "usage: $0 <version> [build]" >&2; exit 2; }
BUILD="${2:-}"

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
NOTARY_CONFIG="${NOTARY_ENV:-$HOME/.config/sessiondrop-release/notary.env}"
if [ -z "${NOTARY_KEY_FILE:-}" ] && [ -r "$NOTARY_CONFIG" ]; then
  # shellcheck source=/dev/null
  source "$NOTARY_CONFIG"
fi
LOG="$ROOT/dist/release/release-$VERSION.log"
STATUS="$ROOT/dist/release/release-$VERSION.status"
mkdir -p "$ROOT/dist/release"
rm -f "$LOG" "$STATUS"

launcher="$(mktemp "${TMPDIR:-/tmp}/sessiondrop-release.XXXXXX")"
mv "$launcher" "$launcher.command"
launcher="$launcher.command"
{
  echo '#!/bin/zsh -li'
  printf 'cd %q || exit 1\n' "$ROOT"
  for var in PUBLISH SKIP_NOTARIZE DRY_RUN NOTARY_ENV NOTARY_PROFILE NOTARY_KEY_FILE NOTARY_KEY_ID NOTARY_ISSUER TEAM SPARKLE_PUBLIC_ED_KEY SPARKLE_KEY_FILE; do
    if [ -n "${!var:-}" ]; then printf 'export %s=%q\n' "$var" "${!var}"; fi
  done
  printf 'scripts/release/release.sh %q %s > %q 2>&1\n' "$VERSION" "${BUILD:+$(printf '%q' "$BUILD")}" "$LOG"
  printf 'echo $? > %q\n' "$STATUS"
  printf 'rm -f %q\n' "$launcher"
} > "$launcher"
chmod 700 "$launcher"

open -a Terminal "$launcher"
echo "==> release.sh $VERSION running in the GUI session; log: $LOG"

# Archive plus notarization takes minutes; give up after an hour.
for _ in $(seq 1 720); do
  [ -s "$STATUS" ] && break
  sleep 5
done
[ -s "$STATUS" ] || { echo "ERROR: no result after 60 minutes; see $LOG" >&2; exit 1; }

code="$(cat "$STATUS")"
tail -n 25 "$LOG"
exit "$code"
