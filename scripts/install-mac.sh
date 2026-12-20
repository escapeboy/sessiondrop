#!/usr/bin/env bash
# Install the latest SessionDrop release into /Applications/SessionDrop.app and start it. No sudo. Idempotent.
# Usage: scripts/install-mac.sh [tag]      (default: latest release of $SESSIONDROP_REPO, escapeboy/sessiondrop)
# Needs only curl (the repo and its releases are public). No gh, no login.
# Env: SESSIONDROP_APP_DIR (default /Applications), SESSIONDROP_NO_OPEN=1 to skip launching,
#      SESSIONDROP_REPO (default escapeboy/sessiondrop),
#      SESSIONDROP_FROM_DIR=<dir with SessionDrop-*.dmg and SHA256SUMS> to skip the download (CI),
#      SESSIONDROP_ALLOW_ADHOC=1 for CI builds that are ad-hoc signed: skips the Team ID and Gatekeeper
#      checks (never use it for a real install).
#
# Release assets: SessionDrop-<version>.dmg (Developer ID signed, notarized), SHA256SUMS, and the
# helper binaries sessiondrop-<os>-<arch>.
#
# What is checked before the old app is touched, on the copy staged next to the target:
#   1. the DMG against SHA256SUMS (catches a bad download; the signature below is the trust anchor)
#   2. codesign --verify --deep --strict
#   3. the app is signed by Team ID UQK5BS5U9A (anchor apple generic + leaf OU)
#   4. spctl -a -t exec: Gatekeeper accepts it (notarized)
#   5. the bundled helper runs and reports the same version
# Then: quit the running app, old -> .SessionDrop.app.old.<rand>, staged -> SessionDrop.app, old deleted.
# Any failure or INT/TERM restores the old app, detaches the DMG and removes partial dirs.
set -euo pipefail

REPO=${SESSIONDROP_REPO:-escapeboy/sessiondrop}
TAG=${1:-}
APP_DIR=${SESSIONDROP_APP_DIR:-/Applications}
APP="$APP_DIR/SessionDrop.app"
TEAM_ID=UQK5BS5U9A
REQUIREMENT="anchor apple generic and certificate leaf[subject.OU] = \"$TEAM_ID\""
ADHOC=${SESSIONDROP_ALLOW_ADHOC:-0}

die() {
  echo "error: $*" >&2
  exit 1
}

[ "$(uname -s)" = "Darwin" ] || die "macOS only"
[ "$(uname -m)" = "arm64" ] || die "arm64 only (got $(uname -m))"
[[ $REPO =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || die "bad SESSIONDROP_REPO: $REPO"
[[ -z $TAG || $TAG =~ ^[A-Za-z0-9._-]+$ ]] || die "bad tag: $TAG"
if [ -z "${SESSIONDROP_FROM_DIR:-}" ]; then
  command -v curl >/dev/null 2>&1 || die "curl not found"
fi
{ [ -d "$APP_DIR" ] && [ -w "$APP_DIR" ]; } || die "$APP_DIR is not writable for this user (no sudo is used)"

if [ "$ADHOC" = 1 ]; then
  {
    echo "################################################################"
    echo "# SESSIONDROP_ALLOW_ADHOC=1: the Team ID and Gatekeeper (spctl) #"
    echo "# checks are SKIPPED. This is for CI builds only. Do not use   #"
    echo "# it to install a release on a real machine.                   #"
    echo "################################################################"
  } >&2
fi

TMP=$(mktemp -d "${TMPDIR:-/tmp}/sessiondrop-install.XXXXXX")
MNT="$TMP/mnt"
MOUNTED=0
NEW=
OLD=
OLD_MOVED=0
COMMITTED=0

cleanup() {
  local rc=$?
  trap - EXIT INT TERM
  if [ "$COMMITTED" = 0 ]; then
    # Roll back: put the old app back if it was moved aside, drop the partial one.
    if [ "$OLD_MOVED" = 1 ] && [ -n "$OLD" ] && [ -e "$OLD" ]; then
      rm -rf "$APP"
      mv "$OLD" "$APP" || echo "error: could not restore the old app from $OLD" >&2
    fi
    [ -z "$NEW" ] || rm -rf "$NEW"
  fi
  if [ "$MOUNTED" = 1 ]; then
    hdiutil detach "$MNT" -quiet || hdiutil detach "$MNT" -force -quiet || true
  fi
  rm -rf "$TMP"
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

fetch() { # fetch <asset> <dest>
  curl -fsSL --proto '=https' --tlsv1.2 --retry 2 -o "$2" "$BASE/$1"
}

if [ -n "${SESSIONDROP_FROM_DIR:-}" ]; then
  cp "$SESSIONDROP_FROM_DIR/SHA256SUMS" "$TMP/" || die "cannot read $SESSIONDROP_FROM_DIR/SHA256SUMS"
  # CI directories made before the DMG existed carry a zip; the DMG wins when both are there.
  cp "$SESSIONDROP_FROM_DIR"/SessionDrop-*.dmg "$TMP/" 2>/dev/null ||
    cp "$SESSIONDROP_FROM_DIR"/SessionDrop-*-arm64.zip "$TMP/" 2>/dev/null ||
    die "no SessionDrop-*.dmg in $SESSIONDROP_FROM_DIR"
else
  if [ -n "$TAG" ]; then
    BASE="https://github.com/$REPO/releases/download/$TAG"
    echo "downloading $TAG release of $REPO ..."
  else
    BASE="https://github.com/$REPO/releases/latest/download"
    echo "downloading latest release of $REPO ..."
  fi
  fetch SHA256SUMS "$TMP/SHA256SUMS" || die "download of SHA256SUMS failed (no such release, or no network)"
  # the name carries the version: SessionDrop-<version>.dmg, taken from the signed-off list
  name=$(awk '{ n = $2; sub(/^\*/, "", n); if (n ~ /^SessionDrop-[A-Za-z0-9._-]+\.dmg$/) { print n; exit } }' "$TMP/SHA256SUMS")
  [ -n "$name" ] || die "SHA256SUMS lists no SessionDrop-<version>.dmg"
  fetch "$name" "$TMP/$name" || die "download of $name failed"
fi

PKG=
for f in "$TMP"/SessionDrop-*.dmg "$TMP"/SessionDrop-*-arm64.zip; do
  [ -e "$f" ] || continue
  [ -z "$PKG" ] || die "more than one SessionDrop package in the release"
  PKG=$f
done
[ -n "$PKG" ] || die "no SessionDrop-*.dmg in the release"
[ -f "$TMP/SHA256SUMS" ] || die "release has no SHA256SUMS"
PKG_NAME=$(basename "$PKG")
VERSION=${PKG_NAME#SessionDrop-}
VERSION=${VERSION%.dmg}
VERSION=${VERSION%-arm64.zip}

# SHA256SUMS also lists the helper binaries, which are not downloaded: check only the package's line.
want=$(awk -v n="$PKG_NAME" '$2 == n || $2 == "*" n { print $1 }' "$TMP/SHA256SUMS")
[ -n "$want" ] || die "SHA256SUMS has no entry for $PKG_NAME"
got=$(shasum -a 256 "$PKG" | awk '{ print $1 }')
[ "$want" = "$got" ] || die "checksum mismatch for $PKG_NAME (expected $want, got $got)"
echo "checksum ok: $PKG_NAME"

# Stage next to the destination (same volume, so the final rename is atomic) and verify there.
NEW=$(mktemp -d "$APP_DIR/.SessionDrop.app.new.XXXXXX")
OLD="$APP_DIR/.SessionDrop.app.old.${NEW##*.}"
case "$PKG" in
*.dmg)
  mkdir "$MNT"
  hdiutil attach -nobrowse -readonly -noautoopen -mountpoint "$MNT" "$PKG" >/dev/null || die "cannot attach $PKG_NAME"
  MOUNTED=1
  [ -d "$MNT/SessionDrop.app" ] || die "the DMG does not contain SessionDrop.app"
  ditto "$MNT/SessionDrop.app" "$NEW" || die "copy to $NEW failed"
  hdiutil detach "$MNT" -quiet || die "cannot detach $PKG_NAME"
  MOUNTED=0
  ;;
*.zip)
  mkdir "$TMP/x"
  ditto -x -k "$PKG" "$TMP/x"
  [ -d "$TMP/x/SessionDrop.app" ] || die "zip does not contain SessionDrop.app"
  ditto "$TMP/x/SessionDrop.app" "$NEW" || die "copy to $NEW failed"
  ;;
esac

codesign --verify --deep --strict "$NEW" || die "staged app fails codesign verification; $APP left untouched"
if [ "$ADHOC" = 1 ]; then
  echo "WARNING: ad-hoc mode, Team ID and Gatekeeper checks skipped" >&2
else
  # "=" in front: the argument is the requirement text, not the path of a requirement file
  codesign --verify --deep --strict -R "=$REQUIREMENT" "$NEW" ||
    die "staged app is not signed by Team ID $TEAM_ID; $APP left untouched"
  spctl -a -t exec -vv "$NEW" || die "Gatekeeper rejects the staged app (not notarized?); $APP left untouched"
fi
helper_out=$("$NEW/Contents/Resources/helpers/sessiondrop-darwin-arm64" version) || die "bundled helper does not run"
grep -Eq "\"helper\": *\"v?${VERSION#v}\"" <<<"$helper_out" ||
  die "bundled helper does not report version $VERSION; $APP left untouched"
echo "staged and verified: $NEW"

# Quit a running SessionDrop (by PID, never by name pattern).
pids=$(pgrep -x SessionDropApp || true)
if [ -n "$pids" ]; then
  echo "quitting running SessionDrop (pid: $(echo "$pids" | tr '\n' ' '))"
  # shellcheck disable=SC2086
  kill -TERM $pids 2>/dev/null || true
  for _ in $(seq 1 50); do
    pgrep -x SessionDropApp >/dev/null || break
    sleep 0.1
  done
  pids=$(pgrep -x SessionDropApp || true)
  if [ -n "$pids" ]; then
    # shellcheck disable=SC2086
    kill -KILL $pids 2>/dev/null || true
    sleep 0.5
  fi
  if pgrep -x SessionDropApp >/dev/null; then
    die "SessionDrop is still running; quit it and retry"
  fi
fi

# Swap. Between the two renames SessionDrop.app is briefly absent; a signal there is handled by cleanup().
if [ -e "$APP" ]; then
  mv "$APP" "$OLD" || die "cannot move the existing $APP aside"
  OLD_MOVED=1
fi
mv "$NEW" "$APP" || die "cannot move the staged app into place"
COMMITTED=1
rm -rf "$OLD"
echo "installed $APP ($PKG_NAME)"

if [ "${SESSIONDROP_NO_OPEN:-0}" != "1" ]; then
  open "$APP"
  echo "started SessionDrop"
fi
