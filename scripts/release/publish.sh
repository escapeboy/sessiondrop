#!/usr/bin/env bash
#
# Publish a release built by release.sh: the DMG, SHA256SUMS and the 3 standalone helpers as a GitHub release
# (DMG first, the appcast after), then a local commit of appcast.xml. The appcast is what installed copies
# read from the main branch (SUFeedURL), so pushing that commit is the step that offers the update.
#
#   scripts/release/publish.sh <version>
#
# Env: SESSIONDROP_REPO (default escapeboy/sessiondrop), DRY_RUN=1 prints the commands.
# Needs `gh` authenticated. No secrets here. The release tag v<version> is created on the current commit
# (--target HEAD), so push that commit to the repository first. Pushing the tag starts .github/workflows/release.yml,
# which verifies the published assets.
set -euo pipefail

VERSION="${1:-}"
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "usage: $0 <x.y.z>" >&2; exit 2; }

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TAG="v$VERSION"
REPO="${SESSIONDROP_REPO:-escapeboy/sessiondrop}"
OUT="$ROOT/dist/release"
DMG="$OUT/SessionDrop-$VERSION.dmg"
APPCAST="$ROOT/appcast.xml"
DRY="${DRY_RUN:-0}"

run() {
  if [ "$DRY" = "1" ]; then printf '+ %q' "$1"; shift; printf ' %q' "$@"; echo; else "$@"; fi
}
die() { echo "ERROR: $*" >&2; exit 1; }

# The pinned key is the placeholder until the release Mac generated the real one: such a build has its updater off
# and is not a release.
PINNED_KEY="$(tr -d '[:space:]' < "$ROOT/mac/sparkle-public-key.txt")"
[[ "$PINNED_KEY" =~ ^[A-Za-z0-9+/]{43}=$ ]] || die "mac/sparkle-public-key.txt is not an EdDSA public key (placeholder?): refusing to publish"
[ ! -e "$OUT/NOT-SHIPPABLE" ] || die "$OUT/NOT-SHIPPABLE exists: the last build used SKIP_NOTARIZE=1"
if [ "$DRY" != "1" ]; then
  for f in "$DMG" "$OUT/SHA256SUMS" "$OUT/sessiondrop-linux-amd64" "$OUT/sessiondrop-linux-arm64" "$OUT/sessiondrop-darwin-arm64"; do
    [ -f "$f" ] || die "$f not found (run release.sh $VERSION first)"
  done
  (cd "$OUT" && shasum -a 256 -c SHA256SUMS) || die "SHA256SUMS does not match the files"
  xcrun stapler validate "$DMG" || die "the DMG is not stapled"
fi
grep -q "releases/download/$TAG/SessionDrop-$VERSION.dmg\"" "$APPCAST" || die "$APPCAST has no item for $VERSION"
grep -q "<sparkle:shortVersionString>$VERSION<" "$APPCAST" || die "$APPCAST has no item for $VERSION"

echo "==> GitHub release $TAG in $REPO"
run gh release create "$TAG" --repo "$REPO" --target "$(git -C "$ROOT" rev-parse HEAD)" \
  --title "SessionDrop $VERSION" --generate-notes \
  "$DMG" "$OUT/SHA256SUMS" "$OUT/sessiondrop-linux-amd64" "$OUT/sessiondrop-linux-arm64" "$OUT/sessiondrop-darwin-arm64"

echo "==> commit appcast.xml"
run git -C "$ROOT" add appcast.xml
run git -C "$ROOT" commit -m "release: appcast for $TAG"
echo "    now push this commit to main of $REPO: installed copies read appcast.xml from there."
