#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d "$ROOT/evidence/icon-generator-XXXXXX")"
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
SDK="$(xcrun --sdk macosx --show-sdk-path)"
xcrun swiftc -sdk "$SDK" -module-cache-path "$WORK/ModuleCache" \
    "$ROOT/scripts/generate-app-icon.swift" -o "$WORK/generate-app-icon"
"$WORK/generate-app-icon" "${1:-$ROOT/Resources}"
