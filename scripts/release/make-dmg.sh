#!/usr/bin/env bash
#
# Package a signed SessionDrop.app into a drag-to-install DMG (Applications link).
#
#   scripts/release/make-dmg.sh <SessionDrop.app> <out.dmg>
set -euo pipefail

APP="${1:?usage: make-dmg.sh <SessionDrop.app> <out.dmg>}"
DMG="${2:?usage: make-dmg.sh <SessionDrop.app> <out.dmg>}"
STAGE="$(dirname "$DMG")/dmg-stage"

[ -d "$APP" ] || { echo "ERROR: $APP not found." >&2; exit 1; }

rm -rf "$STAGE" "$DMG"
mkdir -p "$STAGE"
ditto "$APP" "$STAGE/$(basename "$APP")"
ln -s /Applications "$STAGE/Applications"
hdiutil create -volname "SessionDrop" -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null
rm -rf "$STAGE"
echo "==> $DMG ($(/usr/bin/du -h "$DMG" | cut -f1))"
