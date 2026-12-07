#!/usr/bin/env bash
#
# Build the bundled notchi-modal-helper Go binary into the target output path.
# Used by scripts/reinstall.sh and .github/workflows/release.yml.
#
#   scripts/build-modal-helper.sh <output-binary-path>
#
set -euo pipefail

cd "$(dirname "$0")/.."

OUT="${1:-}"
if [ -z "$OUT" ]; then
  echo "Usage: scripts/build-modal-helper.sh <output-binary-path>" >&2
  exit 1
fi

SRC_DIR="tools/modal-helper"
CACHE_DIR="${TMPDIR:-/tmp}/notchi-modal-helper-cache"
mkdir -p "$CACHE_DIR" "$(dirname "$OUT")"

# Fingerprint the Go module inputs so unchanged rebuilds copy straight from cache.
hash_inputs() {
  shasum -a 256 "$SRC_DIR/go.mod" "$SRC_DIR/go.sum" "$SRC_DIR/main.go" | shasum -a 256 | awk '{print $1}'
}

TARGET_ARCH="${NOTCHI_HELPER_ARCH:-$(uname -m)}"
case "$TARGET_ARCH" in
  arm64|aarch64) GOARCH="arm64" ;;
  x86_64|amd64)  GOARCH="amd64" ;;
  *)             GOARCH="arm64" ;;
esac

KEY="$(hash_inputs)-${GOARCH}"
CACHED="$CACHE_DIR/notchi-modal-helper-${KEY}"

if [ -x "$CACHED" ]; then
  cp "$CACHED" "$OUT"
  chmod +x "$OUT"
  exit 0
fi

if ! command -v go >/dev/null 2>&1; then
  echo "error: 'go' is required to build notchi-modal-helper" >&2
  exit 1
fi

CGO_ENABLED=0 GOOS=darwin GOARCH="$GOARCH" \
  go -C "$SRC_DIR" build -trimpath -ldflags="-s -w" -o "$CACHED" .

cp "$CACHED" "$OUT"
chmod +x "$OUT"
