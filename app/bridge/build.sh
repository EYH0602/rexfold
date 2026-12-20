#!/usr/bin/env bash
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
OUT_DIR="$DIR/.build"
OUT="$OUT_DIR/regroup-herdr-bridge"
SRC="$DIR/Sources/main.swift"

mkdir -p "$OUT_DIR"
xcrun swiftc -swift-version 6 -O -o "$OUT" "$SRC"
chmod +x "$OUT"
echo "Built: $OUT"
