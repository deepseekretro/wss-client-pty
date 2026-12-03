#!/usr/bin/env bash
set -euo pipefail
export PATH="$PATH:/usr/local/go/bin"

OUT_DIR="${1:-./dist}"
mkdir -p "$OUT_DIR"

TARGETS=(
  "linux/amd64"
  "linux/arm64"
  "darwin/arm64"
  "darwin/amd64"
  "windows/amd64"
)

for t in "${TARGETS[@]}"; do
  GOOS="${t%/*}"
  GOARCH="${t#*/}"
  EXT=""
  [[ "$GOOS" == "windows" ]] && EXT=".exe"
  OUT="$OUT_DIR/rb-agent-${GOOS}-${GOARCH}${EXT}"
  echo "Building $OUT ..."
  CGO_ENABLED=0 GOOS="$GOOS" GOARCH="$GOARCH" go build -trimpath -ldflags "-s -w" -o "$OUT" .
done

ls -lh "$OUT_DIR"
