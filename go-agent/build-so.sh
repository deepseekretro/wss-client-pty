#!/usr/bin/env bash
set -euo pipefail
export PATH="$PATH:/usr/local/go/bin"

OUT="${1:-./librb_agent.so}"
echo "Building c-shared library $OUT ..."
CGO_ENABLED=1 go build -buildmode=c-shared -trimpath -ldflags "-s -w" -o "$OUT" .
ls -lh "$OUT"
