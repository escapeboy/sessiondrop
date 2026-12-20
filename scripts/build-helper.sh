#!/usr/bin/env bash
# Local cross-build of the helper for the three targets into dist/, with sha256 sums.
# Usage: scripts/build-helper.sh [version]    (version defaults to "dev")
# Development build: the deliver guard prefix is kept (only the release workflow empties it).
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
VERSION=${1:-dev}
DIST="$ROOT/dist"
mkdir -p "$DIST"
rm -f "$DIST"/sessiondrop-* "$DIST/SHA256SUMS"

for target in linux/amd64 linux/arm64 darwin/arm64; do
  goos=${target%/*}
  goarch=${target#*/}
  GOOS=$goos GOARCH=$goarch "$ROOT/scripts/go.sh" build -trimpath \
    -ldflags "-X github.com/escapeboy/sessiondrop/helper/internal/proto.HelperVersion=${VERSION}" \
    -o "/src/dist/sessiondrop-${goos}-${goarch}" ./cmd/sessiondrop
done

(cd "$DIST" && sha256sum sessiondrop-* | tee SHA256SUMS)
