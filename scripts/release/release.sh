#!/usr/bin/env bash
#
# SessionDrop for macOS release: helpers -> XcodeGen -> archive -> Developer ID export -> checks -> DMG ->
# notarize -> staple -> Sparkle EdDSA signature -> appcast item -> SHA256SUMS. Modelled on
# utro-daemon/macos/scripts/release.sh.
#
#   scripts/release/release.sh <version> [build]
#       <version>  CFBundleShortVersionString, e.g. 0.2.0 (the tag will be v<version>)
#       [build]    CFBundleVersion, an integer Sparkle compares; default MAJOR*10000+MINOR*100+PATCH
#
# Env:
#   TEAM=UQK5BS5U9A           Developer ID team.
#   SKIP_NOTARIZE=1           build, sign and DMG only. Not shippable: publish.sh refuses it.
#   NOTARY_KEY_FILE / NOTARY_KEY_ID / NOTARY_ISSUER
#                             App Store Connect API key. Read from $NOTARY_ENV (default ~/.config/sessiondrop-release/notary.env)
#                             when unset. Without them NOTARY_PROFILE (keychain profile) is used.
#   SPARKLE_PUBLIC_ED_KEY     optional; must equal mac/sparkle-public-key.txt (the default).
#   SPARKLE_KEY_FILE          exported EdDSA private key (default ~/.config/sessiondrop-release/sparkle_ed25519.key);
#                             the keychain account `sessiondrop` is the fallback.
#   PUBLISH=1                 after a green build, run scripts/release/publish.sh (GitHub release + appcast commit).
#   DRY_RUN=1                 print every command instead of running it (a placeholder Sparkle key is then allowed).
#
# Output (dist/release/): SessionDrop-<version>.dmg, SHA256SUMS (dmg + 3 helpers), sessiondrop-<os>-<arch> (3 helpers).
# The appcast item goes into appcast.xml at the repository root.
#
# Needs the GUI (Aqua) session: codesign and the Sparkle key live in the login keychain. From an agent shell
# use scripts/release/release-via-gui-session.sh. No signing keys exist in CI. This script never reads or prints secrets.
set -euo pipefail

VERSION="${1:-}"
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "usage: $0 <x.y.z> [build]" >&2; exit 2; }
IFS=. read -r V_MAJOR V_MINOR V_PATCH <<< "$VERSION"
BUILD="${2:-$((V_MAJOR * 10000 + V_MINOR * 100 + V_PATCH))}"
[[ "$BUILD" =~ ^[0-9]+$ ]] || { echo "build must be an integer" >&2; exit 2; }

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
MAC="$ROOT/mac"
TEAM="${TEAM:-UQK5BS5U9A}"
NOTARY_PROFILE="${NOTARY_PROFILE:-lattice-notary}"
TAG="v$VERSION"
OUT="$ROOT/dist/release"
DERIVED="$MAC/.build/DerivedData"
HELPERS="$MAC/.build/helpers"
ARCHIVE="$OUT/SessionDrop.xcarchive"
EXPORT="$OUT/export"
APP="$EXPORT/SessionDrop.app"
HELPER="$APP/Contents/Resources/helpers/sessiondrop-darwin-arm64"
DMG="$OUT/SessionDrop-$VERSION.dmg"
APPCAST="$ROOT/appcast.xml"
SPARKLE_BIN="$DERIVED/SourcePackages/artifacts/sparkle/Sparkle/bin"
PLACEHOLDER_KEY="REPLACE_WITH_SESSIONDROP_ED_PUBLIC_KEY"
DRY="${DRY_RUN:-0}"

run() {
  if [ "$DRY" = "1" ]; then printf '+ %q' "$1"; shift; printf ' %q' "$@"; echo; else "$@"; fi
}
step() { echo "==> $*"; }
die() { echo "ERROR: $*" >&2; exit 1; }

NOTARY_ENV="${NOTARY_ENV:-$HOME/.config/sessiondrop-release/notary.env}"
if [ -z "${NOTARY_KEY_FILE:-}" ] && [ -r "$NOTARY_ENV" ]; then
  # shellcheck source=/dev/null
  source "$NOTARY_ENV"
fi
[ "${PUBLISH:-0}" = "1" ] && [ "${SKIP_NOTARIZE:-0}" = "1" ] && die "PUBLISH=1 with SKIP_NOTARIZE=1 would ship an un-notarized DMG"

step "SessionDrop $VERSION (build $BUILD)$([ "$DRY" = "1" ] && echo ' [dry run]' || true)"
# One appcast item per version, and builds only grow: Sparkle compares sparkle:version (CFBundleVersion).
# A second run for the same version would leave an item with a stale signature next to the new one.
if [ "$DRY" != "1" ] && grep -q "<sparkle:shortVersionString>$VERSION<" "$APPCAST" 2>/dev/null; then
  die "appcast.xml already has $VERSION; remove that item first if this version was never published"
fi
TOP_BUILD="$(sed -n 's/.*<sparkle:version>\([0-9]*\)<.*/\1/p' "$APPCAST" 2>/dev/null | head -1)"
if [ -n "$TOP_BUILD" ] && [ "$BUILD" -le "$TOP_BUILD" ]; then
  die "build $BUILD is not greater than the newest appcast build $TOP_BUILD"
fi
for tool in xcodegen xcodebuild codesign lipo hdiutil shasum; do
  command -v "$tool" >/dev/null || die "$tool not found"
done
command -v go >/dev/null || command -v docker >/dev/null || die "neither go nor docker found (the helpers need one)"

IDENT="$(security find-identity -v -p codesigning ${SIGN_KEYCHAIN:+"$SIGN_KEYCHAIN"} 2>/dev/null | sed -nE "s/.*\"(Developer ID Application:.*\\($TEAM\\))\".*/\\1/p" | head -n 1 || true)"
if [ -z "$IDENT" ]; then
  [ "$DRY" = "1" ] || die "no 'Developer ID Application (...$TEAM)' identity in the keychain (GUI session?)"
  IDENT="Developer ID Application: PRICEX LTD EOOD ($TEAM)"
fi
echo "    identity: $IDENT"

# The public key every installed copy trusts, pinned in the repo. A bundle with another key makes every
# installed copy reject the update, so a placeholder or a different key stops the release here.
PINNED_KEY="$(tr -d '[:space:]' < "$MAC/sparkle-public-key.txt")"
if [[ "$PINNED_KEY" =~ ^[A-Za-z0-9+/]{43}=$ ]]; then
  :
elif [ "$DRY" = "1" ]; then
  echo "WARNING: mac/sparkle-public-key.txt is not an EdDSA public key (dry run continues)" >&2
else
  die "mac/sparkle-public-key.txt is not an EdDSA public key (still the placeholder? run scripts/release/sparkle-keys.sh on the release Mac and put the key there)"
fi
KEY="${SPARKLE_PUBLIC_ED_KEY:-$PINNED_KEY}"
[ "$KEY" = "$PINNED_KEY" ] || die "SPARKLE_PUBLIC_ED_KEY differs from mac/sparkle-public-key.txt; installed copies would reject the update"
[ "$KEY" != "$PLACEHOLDER_KEY" ] || [ "$DRY" = "1" ] || die "the Sparkle key is the placeholder"
echo "    Sparkle public key: $KEY"

# 1. Helpers: the macOS one is Developer ID signed (hardened runtime, timestamp) before it is embedded.
step "build-helpers (v$VERSION, Developer ID)"
run env HELPER_IDENTITY="$IDENT" ${SIGN_KEYCHAIN:+SIGN_KEYCHAIN="$SIGN_KEYCHAIN"} "$ROOT/scripts/release/build-helpers.sh" "$TAG" "$HELPERS"

# 2. Project and packages (Sparkle's tools land in this DerivedData).
step "xcodegen"
if [ "$DRY" = "1" ]; then echo "+ (cd $MAC && xcodegen generate --spec project.yml --project .)"; else (cd "$MAC" && xcodegen generate --spec project.yml --project .); fi
step "resolve packages"
run xcodebuild -project "$MAC/SessionDrop.xcodeproj" -scheme SessionDrop -derivedDataPath "$DERIVED" -resolvePackageDependencies

# 3. Archive and export.
step "archive (Release)"
run rm -rf "$ARCHIVE" "$EXPORT"
run xcodebuild -project "$MAC/SessionDrop.xcodeproj" -scheme SessionDrop -configuration Release \
  -derivedDataPath "$DERIVED" -archivePath "$ARCHIVE" -destination 'generic/platform=macOS' \
  MARKETING_VERSION="$VERSION" CURRENT_PROJECT_VERSION="$BUILD" DEVELOPMENT_TEAM="$TEAM" \
  CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="Developer ID Application" \
  SPARKLE_PUBLIC_ED_KEY="$KEY" ${SIGN_KEYCHAIN:+OTHER_CODE_SIGN_FLAGS="--timestamp --keychain $SIGN_KEYCHAIN"} archive
step "exportArchive (developer-id)"
run xcodebuild -exportArchive -archivePath "$ARCHIVE" -exportPath "$EXPORT" \
  -exportOptionsPlist "$ROOT/scripts/release/ExportOptions.plist"

# 4. Checks.
check_signature() {
  local target="$1" info
  info="$(codesign -dv --verbose=4 "$target" 2>&1)"
  grep -q "TeamIdentifier=$TEAM" <<< "$info" || die "$target: Team ID is not $TEAM"
  grep -Eq "flags=.*runtime" <<< "$info" || die "$target: no hardened runtime"
  grep -q "^Timestamp=" <<< "$info" || die "$target: no secure timestamp"
  [ "$(lipo -archs "$target")" = "arm64" ] || die "$target: not arm64 only ($(lipo -archs "$target"))"
}
plist_get() { /usr/libexec/PlistBuddy -c "Print :$1" "$APP/Contents/Info.plist"; }
step "verify signatures and bundle"
if [ "$DRY" = "1" ]; then
  echo "+ codesign --verify --deep --strict; Team ID, hardened runtime, timestamp, lipo arm64 on app, helper and Sparkle;"
  echo "+ SUPublicEDKey == $KEY, version/build, helpers/VERSION == $TAG, empty deliver guard"
else
  [ -d "$APP" ] || die "export produced no SessionDrop.app"
  codesign --verify --deep --strict --verbose=1 "$APP"
  codesign --verify --strict --verbose=1 "$HELPER"
  check_signature "$APP/Contents/MacOS/SessionDropApp"
  check_signature "$HELPER"
  # Capture first: with pipefail, `cmd | grep -q` fails when grep exits early (SIGPIPE).
  helper_info="$(codesign -dv "$HELPER" 2>&1)"
  grep -q "Identifier=net.fleetq.sessiondrop.helper" <<< "$helper_info" || die "helper identifier is not net.fleetq.sessiondrop.helper"
  sparkle_info="$(codesign -dv "$APP/Contents/Frameworks/Sparkle.framework" 2>&1)"
  grep -q "TeamIdentifier=$TEAM" <<< "$sparkle_info" || die "Sparkle.framework is not signed by $TEAM (library validation would refuse it)"
  [ "$(plist_get SUPublicEDKey)" = "$KEY" ] || die "SUPublicEDKey in the bundle does not match the Sparkle key"
  [ "$(plist_get SUFeedURL)" = "https://raw.githubusercontent.com/escapeboy/sessiondrop/main/appcast.xml" ] || die "unexpected SUFeedURL"
  [ "$(plist_get CFBundleShortVersionString)" = "$VERSION" ] || die "CFBundleShortVersionString is not $VERSION"
  [ "$(plist_get CFBundleVersion)" = "$BUILD" ] || die "CFBundleVersion is not $BUILD"
  [ "$(plist_get CFBundleIdentifier)" = "net.fleetq.sessiondrop" ] || die "CFBundleIdentifier is not net.fleetq.sessiondrop"
  [ "$(plist_get LSUIElement)" = "true" ] || die "LSUIElement is not true"
  [ "$(cat "$APP/Contents/Resources/helpers/VERSION")" = "$TAG" ] || die "helpers/VERSION is not $TAG"
  helper_version="$("$HELPER" version)"
  grep -Eq "\"helper\": *\"$TAG\"" <<< "$helper_version" || die "the darwin helper reports '$helper_version', not $TAG"
  for h in sessiondrop-linux-amd64 sessiondrop-linux-arm64 sessiondrop-darwin-arm64; do
    [ -s "$APP/Contents/Resources/helpers/$h" ] || die "$h missing from the bundle"
    if [ "$h" = sessiondrop-darwin-arm64 ]; then
      # exportArchive signs nested code again (new special slots, so page 0 changes); the code must not change
      unsigned="$(mktemp -d)"
      cp "$HELPERS/$h" "$unsigned/built"; cp "$APP/Contents/Resources/helpers/$h" "$unsigned/bundled"
      codesign --remove-signature "$unsigned/built"; codesign --remove-signature "$unsigned/bundled"
      cmp -s "$unsigned/built" "$unsigned/bundled" || die "$h in the bundle differs from the one built (signature aside)"
      rm -rf "$unsigned"
    else
      cmp -s "$HELPERS/$h" "$APP/Contents/Resources/helpers/$h" || die "$h in the bundle differs from the one built"
    fi
    if command -v go >/dev/null; then
      guard="$(cd "$ROOT" && go run scripts/guardcheck.go "$APP/Contents/Resources/helpers/$h" 2>&1 || true)"
      case "$guard" in *"guard length 0") ;; *) die "deliver guard is not empty in $h: $guard" ;; esac
    else
      echo "    (no local go: deliver guard check of $h skipped; release.yml and bundle.yml check it)"
    fi
  done
fi

# 5. DMG.
step "make-dmg"
run "$ROOT/scripts/release/make-dmg.sh" "$APP" "$DMG"

# 6. Notarize and staple.
if [ "${SKIP_NOTARIZE:-0}" = "1" ]; then
  step "SKIP_NOTARIZE=1: $DMG is not notarized (not shippable)"
  run touch "$OUT/NOT-SHIPPABLE"
else
  run rm -f "$OUT/NOT-SHIPPABLE"
  step "codesign DMG"
  run codesign --force ${SIGN_KEYCHAIN:+--keychain "$SIGN_KEYCHAIN"} --sign "$IDENT" --timestamp "$DMG"
  if [ -n "${NOTARY_KEY_FILE:-}" ]; then
    step "notarytool submit (API key) and wait"
    run xcrun notarytool submit "$DMG" --key "$NOTARY_KEY_FILE" \
      --key-id "${NOTARY_KEY_ID:?NOTARY_KEY_ID is required with NOTARY_KEY_FILE}" \
      --issuer "${NOTARY_ISSUER:?NOTARY_ISSUER is required with NOTARY_KEY_FILE}" --wait
  else
    step "notarytool submit (profile $NOTARY_PROFILE) and wait"
    run xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait
  fi
  step "staple and validate"
  run xcrun stapler staple "$DMG"
  run xcrun stapler validate "$DMG"
  run spctl -a -t open --context context:primary-signature -vv "$DMG"
  if [ "$DRY" != "1" ]; then
    spctl_info="$(spctl -a -t exec -vv "$APP" 2>&1)" || true
    echo "$spctl_info" >&2
    grep -q "Notarized Developer ID" <<< "$spctl_info" \
      || die "spctl does not report 'Notarized Developer ID' for the app"
  fi
fi

# 7. Sparkle EdDSA signature (of the stapled DMG: the file users download).
step "sign_update (account sessiondrop)"
if [ "$DRY" = "1" ]; then
  echo "+ $SPARKLE_BIN/sign_update --ed-key-file <key file> or --account sessiondrop $DMG"
  ENCLOSURE_ATTRS='sparkle:edSignature="<dry-run>" length="0"'
else
  [ -x "$SPARKLE_BIN/sign_update" ] || die "sign_update not found under $SPARKLE_BIN"
  # The exported key file avoids a keychain dialog that would block an unattended run; the keychain
  # account is the fallback.
  KEY_FILE="${SPARKLE_KEY_FILE:-$HOME/.config/sessiondrop-release/sparkle_ed25519.key}"
  if [ -r "$KEY_FILE" ]; then
    SIG_LINE="$("$SPARKLE_BIN/sign_update" --ed-key-file "$KEY_FILE" "$DMG")"
  else
    SIG_LINE="$("$SPARKLE_BIN/sign_update" --account sessiondrop "$DMG")"
  fi
  case "$SIG_LINE" in
    *edSignature=*) ;;
    *) die "sign_update gave no signature" ;;
  esac
  case "$SIG_LINE" in
    *length=*) ENCLOSURE_ATTRS="$SIG_LINE" ;;
    *) ENCLOSURE_ATTRS="$SIG_LINE length=\"$(/usr/bin/stat -f%z "$DMG")\"" ;;
  esac
fi
echo "    $ENCLOSURE_ATTRS"

# 8. Appcast item, newest first.
step "appcast.xml"
PUBDATE="$(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S +0000')"
ITEM=$(cat <<EOF
    <item>
      <title>SessionDrop $VERSION</title>
      <sparkle:version>$BUILD</sparkle:version>
      <sparkle:shortVersionString>$VERSION</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>14.0</sparkle:minimumSystemVersion>
      <pubDate>$PUBDATE</pubDate>
      <enclosure url="https://github.com/escapeboy/sessiondrop/releases/download/$TAG/SessionDrop-$VERSION.dmg" $ENCLOSURE_ATTRS type="application/octet-stream" />
    </item>
EOF
)
if [ "$DRY" = "1" ]; then
  echo "$ITEM"
else
  ITEM="$ITEM" awk '
    !done && /^[[:space:]]*<item>/ { print ENVIRON["ITEM"]; done=1 }
    !done && /<\/channel>/         { print ENVIRON["ITEM"]; done=1 }
    { print }
  ' "$APPCAST" > "$APPCAST.tmp" && mv "$APPCAST.tmp" "$APPCAST"
  grep -q 'sparkle:edSignature=' "$APPCAST" || die "appcast has no signature"
fi

# 9. Standalone helpers and checksums (the release assets next to the DMG).
step "SHA256SUMS (dmg + 3 helpers)"
if [ "$DRY" = "1" ]; then
  echo "+ cp $APP/Contents/Resources/helpers/sessiondrop-* $OUT/ ; (cd $OUT && shasum -a 256 SessionDrop-$VERSION.dmg sessiondrop-linux-amd64 sessiondrop-linux-arm64 sessiondrop-darwin-arm64 > SHA256SUMS)"
else
  for h in sessiondrop-linux-amd64 sessiondrop-linux-arm64 sessiondrop-darwin-arm64; do
    # the bundled copies, so the published darwin helper is byte for byte the one the app installs
    cp "$APP/Contents/Resources/helpers/$h" "$OUT/$h"
  done
  (cd "$OUT" && shasum -a 256 "SessionDrop-$VERSION.dmg" sessiondrop-linux-amd64 sessiondrop-linux-arm64 sessiondrop-darwin-arm64 > SHA256SUMS && cat SHA256SUMS)
fi

echo
step "artifacts"
echo "    DMG:     $DMG"
echo "    sums:    $OUT/SHA256SUMS"
echo "    appcast: $APPCAST"

# 10. Publish only on request.
if [ "${PUBLISH:-0}" = "1" ]; then
  run "$ROOT/scripts/release/publish.sh" "$VERSION"
else
  echo "    publish: PUBLISH=1 $0 $VERSION, or $ROOT/scripts/release/publish.sh $VERSION"
fi
