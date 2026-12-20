#!/usr/bin/env bash
# Run SwiftPM in a container (Devbox has no Swift). Usage: scripts/swift.sh build | test | run sessiondropctl …
# Host network so sessiondropctl can ssh to localhost; ~/.ssh/sessiondrop-e2e* mounted read-only for e2e.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
mkdir -p "$ROOT/.cache/swift-home"
exec docker run --rm -i --network host -u "$(id -u):$(id -g)" \
  -v "$ROOT:/src" -w /src/mac -e HOME=/src/.cache/swift-home \
  -v "$HOME/.ssh/sessiondrop-e2e:/keys/sessiondrop-e2e:ro" -v "$HOME/.ssh/known_hosts.sessiondrop-e2e:/keys/known_hosts:ro" \
  swift:6.4.4-noble swift "$@"
