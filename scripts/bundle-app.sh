#!/usr/bin/env bash
# Build SessionDrop.app (arm64) through the XcodeGen project, ad-hoc sign it, zip it and write SHA256SUMS.
# Runs on macOS. This is the dev/CI bundle (updater off: placeholder Sparkle key). The shipped, Developer ID
# signed and notarized DMG comes from scripts/release/release.sh.
# Usage: scripts/bundle-app.sh <version> <out-dir>      e.g. scripts/bundle-app.sh v0.1.0 dist
#   <version> is used verbatim for the zip name and the helper's HelperVersion (e.g. the release tag);
#   CFBundleShortVersionString gets it without a leading "v".
# Output in <out-dir>: SessionDrop.app, SessionDrop-<version>-arm64.zip, sessiondrop-<os>-<arch> (3 helpers), SHA256SUMS.
#
# Docs consulted 2026-12-20:
#   xcodebuild build settings CODE_SIGN_IDENTITY=- (ad-hoc), ENABLE_HARDENED_RUNTIME: man xcodebuild; `xcodebuild -showBuildSettings`
#   XcodeGen project spec: https://github.com/yonaskolb/XcodeGen/blob/master/Docs/ProjectSpec.md
#   codesign --verify --deep: man codesign (CODESIGN(1))
#   ditto -c -k --keepParent (zip that keeps the bundle as top-level entry): man ditto (DITTO(1))
set -euo pipefail

if [ $# -ne 2 ]; then
  echo "usage: $0 <version> <out-dir>" >&2
  exit 2
fi
VERSION=$1
OUT_ARG=$2

if [ "$(uname -s)" != "Darwin" ]; then
  echo "error: bundle-app.sh must run on macOS (needs xcodebuild, codesign, ditto, PlistBuddy)" >&2
  exit 1
fi
if [ "$(uname -m)" != "arm64" ]; then
  echo "error: arm64 host required (got $(uname -m))" >&2
  exit 1
fi
case "$VERSION" in
  *[!A-Za-z0-9._+-]* | "")
    echo "error: invalid version '$VERSION'" >&2
    exit 2
    ;;
esac
for tool in xcodegen xcodebuild; do
  command -v "$tool" >/dev/null || {
    echo "error: $tool not found (brew install xcodegen; Xcode)" >&2
    exit 1
  }
done

ROOT=$(cd "$(dirname "$0")/.." && pwd)
mkdir -p "$OUT_ARG"
OUT=$(cd "$OUT_ARG" && pwd)
MAC="$ROOT/mac"
HELPERS="$MAC/.build/helpers"
DERIVED="$MAC/.build/DerivedData"
PLIST_VERSION=${VERSION#v}
BUILD=0
if [[ "$PLIST_VERSION" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)$ ]]; then
  BUILD=$((BASH_REMATCH[1] * 10000 + BASH_REMATCH[2] * 100 + BASH_REMATCH[3]))
fi
APP="$OUT/SessionDrop.app"
ZIP="$OUT/SessionDrop-${VERSION}-arm64.zip"
PB=/usr/libexec/PlistBuddy

rm -f "$OUT/SHA256SUMS" "$ZIP"
rm -rf "$APP"

# 1. Helpers (release build, empty deliver guard, ad-hoc signed macOS helper) into the folder project.yml embeds.
"$ROOT/scripts/release/build-helpers.sh" "$VERSION" "$HELPERS"

# 2. Project and app, ad-hoc signed, hardened runtime off (an ad-hoc app cannot load Sparkle under library validation).
(cd "$MAC" && xcodegen generate --spec project.yml --project .)
rm -rf "$DERIVED/Build/Products"
xcodebuild -project "$MAC/SessionDrop.xcodeproj" -scheme SessionDrop -configuration Release \
  -derivedDataPath "$DERIVED" -destination 'generic/platform=macOS' \
  MARKETING_VERSION="$PLIST_VERSION" CURRENT_PROJECT_VERSION="$BUILD" \
  DEVELOPMENT_TEAM="" CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="-" \
  CODE_SIGN_ENTITLEMENTS=SessionDrop.entitlements ENABLE_HARDENED_RUNTIME=NO OTHER_CODE_SIGN_FLAGS="" \
  build
BUILT="$DERIVED/Build/Products/Release/SessionDrop.app"
[ -d "$BUILT" ] || {
  echo "error: $BUILT not built" >&2
  exit 1
}
ditto "$BUILT" "$APP"

# 3. Check the contract before zipping.
plist_get() { "$PB" -c "Print :$1" "$APP/Contents/Info.plist"; }
[ "$(plist_get CFBundleIdentifier)" = "net.fleetq.sessiondrop" ] || {
  echo "error: CFBundleIdentifier != net.fleetq.sessiondrop" >&2
  exit 1
}
[ "$(plist_get CFBundleExecutable)" = "SessionDropApp" ] || {
  echo "error: CFBundleExecutable != SessionDropApp" >&2
  exit 1
}
[ "$(plist_get LSUIElement)" = "true" ] || {
  echo "error: LSUIElement is not true" >&2
  exit 1
}
[ "$(plist_get CFBundleShortVersionString)" = "$PLIST_VERSION" ] || {
  echo "error: CFBundleShortVersionString != $PLIST_VERSION" >&2
  exit 1
}
[ "$(plist_get SUPublicEDKey)" = "REPLACE_WITH_SESSIONDROP_ED_PUBLIC_KEY" ] || {
  echo "error: SUPublicEDKey is not the placeholder: a dev/CI bundle must keep the updater off" >&2
  exit 1
}
[ "$(plist_get SUFeedURL)" = "https://raw.githubusercontent.com/escapeboy/sessiondrop/main/appcast.xml" ] || {
  echo "error: unexpected SUFeedURL" >&2
  exit 1
}
for h in sessiondrop-linux-amd64 sessiondrop-linux-arm64 sessiondrop-darwin-arm64; do
  [ -s "$APP/Contents/Resources/helpers/$h" ] || {
    echo "error: $h missing from the bundle" >&2
    exit 1
  }
  cp "$APP/Contents/Resources/helpers/$h" "$OUT/$h"
done
[ "$(cat "$APP/Contents/Resources/helpers/VERSION")" = "$VERSION" ] || {
  echo "error: helpers/VERSION != $VERSION" >&2
  exit 1
}
[ -d "$APP/Contents/Frameworks/Sparkle.framework" ] || {
  echo "error: Sparkle.framework is not embedded" >&2
  exit 1
}
codesign --verify --deep --strict --verbose=2 "$APP"

# 4. Zip and checksums.
ditto -c -k --keepParent "$APP" "$ZIP"
(
  cd "$OUT"
  shasum -a 256 "SessionDrop-${VERSION}-arm64.zip" sessiondrop-linux-amd64 sessiondrop-linux-arm64 sessiondrop-darwin-arm64 >SHA256SUMS
  cat SHA256SUMS
)
echo "bundle: $APP"
echo "zip:    $ZIP"
