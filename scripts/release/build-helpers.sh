#!/usr/bin/env bash
# Build the three sessiondrop helpers (linux/amd64, linux/arm64, darwin/arm64) for the app bundle.
# Usage: scripts/release/build-helpers.sh <helper-version> <out-dir>
#   <helper-version> is used verbatim for proto.HelperVersion and for <out-dir>/VERSION (the release tag, e.g. v0.1.3).
#   <out-dir> must be inside the repository when there is no local Go (the container mounts the repo).
# Release build: the deliver guard prefix is empty (the dev build keeps it).
# The darwin helper is signed before Xcode embeds it (the Copy Files phase does not sign):
#   - default: ad-hoc, for dev and CI builds;
#   - HELPER_IDENTITY="Developer ID Application: ...": Developer ID, hardened runtime, secure timestamp.
#     SIGN_KEYCHAIN optionally names the keychain. Needs the GUI session (login keychain).
# Output: sessiondrop-linux-amd64, sessiondrop-linux-arm64, sessiondrop-darwin-arm64, VERSION.
set -euo pipefail

if [ $# -ne 2 ]; then
  echo "usage: $0 <helper-version> <out-dir>" >&2
  exit 2
fi
VERSION=$1
case "$VERSION" in
  *[!A-Za-z0-9._+-]* | "")
    echo "error: invalid version '$VERSION'" >&2
    exit 2
    ;;
esac
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
mkdir -p "$2"
OUT=$(cd "$2" && pwd)
IDENTIFIER=net.fleetq.sessiondrop.helper

LDFLAGS="-X github.com/escapeboy/sessiondrop/helper/internal/proto.HelperVersion=${VERSION} -X github.com/escapeboy/sessiondrop/helper/internal/deliver.GuardPrefix="
build_helper() { # goos goarch
  local goos=$1 goarch=$2 out="$OUT/sessiondrop-$1-$2"
  if command -v go >/dev/null 2>&1; then
    (cd "$ROOT/helper" && CGO_ENABLED=0 GOOS="$goos" GOARCH="$goarch" go build -trimpath -ldflags "$LDFLAGS" -o "$out" ./cmd/sessiondrop)
  else
    local rel="${out#"$ROOT"/}"
    [ "$rel" != "$out" ] || {
      echo "error: without a local Go, <out-dir> must be inside the repo" >&2
      exit 1
    }
    GOOS="$goos" GOARCH="$goarch" "$ROOT/scripts/go.sh" build -trimpath -ldflags "$LDFLAGS" -o "/src/$rel" ./cmd/sessiondrop
  fi
  chmod 755 "$out"
}

rm -f "$OUT"/sessiondrop-linux-* "$OUT"/sessiondrop-darwin-* "$OUT/VERSION"
for t in linux/amd64 linux/arm64 darwin/arm64; do
  build_helper "${t%/*}" "${t#*/}"
done
# The app compares this with `sessiondrop version` on a machine (first connection, spec 8).
printf '%s\n' "$VERSION" >"$OUT/VERSION"

if [ "$(uname -s)" = "Darwin" ]; then
  darwin="$OUT/sessiondrop-darwin-arm64"
  if [ -n "${HELPER_IDENTITY:-}" ]; then
    echo "==> codesign darwin helper (Developer ID, hardened runtime, timestamp)"
    codesign --force --options runtime --timestamp --identifier "$IDENTIFIER" \
      ${SIGN_KEYCHAIN:+--keychain "$SIGN_KEYCHAIN"} -s "$HELPER_IDENTITY" "$darwin"
  else
    echo "==> codesign darwin helper (ad-hoc)"
    codesign --force --identifier "$IDENTIFIER" -s - "$darwin"
  fi
  codesign --verify --strict --verbose=1 "$darwin"
elif [ -n "${HELPER_IDENTITY:-}" ]; then
  echo "error: HELPER_IDENTITY needs macOS (codesign)" >&2
  exit 1
fi
ls -l "$OUT"
