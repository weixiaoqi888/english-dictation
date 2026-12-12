#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
RUN="$(mktemp -d "$ROOT/evidence/run-XXXXXX")"
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
SWIFT="$DEVELOPER_DIR/Toolchains/XcodeDefault.xctoolchain/usr/bin/swift"
export CLANG_MODULE_CACHE_PATH="$RUN/ModuleCache"
export SWIFTPM_MODULECACHE_OVERRIDE="$RUN/ModuleCache"
export B1_TEST_ROOT="$RUN/test-data"
mkdir -p "$B1_TEST_ROOT" "$RUN/tmp"
touch "$B1_TEST_ROOT/.b1-test-root"
export TMPDIR="$RUN/tmp/"
FLAGS=(--package-path "$ROOT" --scratch-path "$RUN/build" --cache-path "$RUN/cache" --config-path "$RUN/config" --security-path "$RUN/security" --disable-automatic-resolution)
printf 'Evidence: %s\n' "$RUN"
status=0
"$SWIFT" build "${FLAGS[@]}" --product RecoveryProbe > "$RUN/build.log" 2>&1 || status=$?
cat "$RUN/build.log"
if [ "$status" -ne 0 ]; then exit "$status"; fi
export B1_PROBE="$("$SWIFT" build "${FLAGS[@]}" --show-bin-path)/RecoveryProbe"
"$SWIFT" test "${FLAGS[@]}" > "$RUN/tests.log" 2>&1 || status=$?
cat "$RUN/tests.log"
printf 'EXIT_CODE=%s\n' "$status" | tee "$RUN/exit-status.txt"
exit "$status"
