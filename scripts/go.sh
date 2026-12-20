#!/usr/bin/env bash
# Run the Go toolchain in a container (Devbox has no Go). Usage: scripts/go.sh test ./...
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
mkdir -p "$ROOT/.cache/go-build" "$ROOT/.cache/go-mod"
exec docker run --rm -u "$(id -u):$(id -g)" -v "$ROOT:/src" -w /src/helper \
  -e GOCACHE=/src/.cache/go-build -e GOMODCACHE=/src/.cache/go-mod -e CGO_ENABLED=0 \
  -e GOOS="${GOOS:-linux}" -e GOARCH="${GOARCH:-amd64}" -e HOME=/tmp \
  golang:1.26.10 go "$@"
