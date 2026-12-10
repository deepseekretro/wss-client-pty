#!/usr/bin/env bash
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$DIR/.." && pwd)"
OUT_JAR="${1:-$DIR/dist/WorkbenchTTY-2.0.0.jar}"
PAPER_API="${PAPER_API:-}"

# 1. Build go-agent librb_agent.so if not already placed in resources
SO_AMD64="$DIR/src/main/resources/native/linux-amd64/librb_agent.so"
if [ ! -f "$SO_AMD64" ] && command -v go >/dev/null 2>&1; then
    mkdir -p "$(dirname "$SO_AMD64")"
    (cd "$ROOT/go-agent" && GOOS=linux GOARCH=amd64 CGO_ENABLED=1 go build -buildmode=c-shared -trimpath -ldflags "-s -w" -o "$SO_AMD64" .)
fi

# 2. Locate Paper/Spigot API jar
if [ -z "$PAPER_API" ]; then
    for cand in "$DIR"/lib/paper-api*.jar /home/container/cache/patched_*.jar /home/container/server.jar; do
        if [ -f "$cand" ]; then
            PAPER_API="$cand"
            break
        fi
    done
fi
if [ -z "$PAPER_API" ] || [ ! -f "$PAPER_API" ]; then
    echo "ERROR: Set PAPER_API=/path/to/paper-api.jar (or put it in java-plugin/lib/)" >&2
    exit 1
fi

# 3. Compile Java + package JAR
BUILD="$DIR/build"
rm -rf "$BUILD"
mkdir -p "$BUILD/classes" "$(dirname "$OUT_JAR")"

javac --release 21 -cp "$PAPER_API" -d "$BUILD/classes"     "$DIR/src/main/java/com/workbench/RbAgent.java"     "$DIR/src/main/java/com/workbench/WorkbenchTTYPlugin.java"

cp -a "$DIR/src/main/resources/." "$BUILD/classes/"
jar cf "$OUT_JAR" -C "$BUILD/classes" .
ls -lh "$OUT_JAR"
