#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
RUN="$(mktemp -d "$ROOT/evidence/architecture-XXXXXX")"
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
SWIFT="$DEVELOPER_DIR/Toolchains/XcodeDefault.xctoolchain/usr/bin/swift"
export CLANG_MODULE_CACHE_PATH="$RUN/ModuleCache"
export SWIFTPM_MODULECACHE_OVERRIDE="$RUN/ModuleCache"
mkdir -p "$RUN/tmp"
export TMPDIR="$RUN/tmp/"
printf 'Evidence: %s\n' "$RUN"
for architecture in arm64 x86_64; do
    FLAGS=(--package-path "$ROOT" --scratch-path "$RUN/$architecture/build" --cache-path "$RUN/$architecture/cache" --config-path "$RUN/$architecture/config" --security-path "$RUN/$architecture/security" --disable-automatic-resolution --arch "$architecture")
    mkdir -p "$RUN/$architecture"
    status=0
    "$SWIFT" build "${FLAGS[@]}" --product RecoveryProbe > "$RUN/$architecture/build.log" 2>&1 || status=$?
    cat "$RUN/$architecture/build.log"
    printf 'EXIT_CODE=%s\n' "$status" > "$RUN/$architecture/exit-status.txt"
    if [ "$status" -ne 0 ]; then exit "$status"; fi
    BINARY="$("$SWIFT" build "${FLAGS[@]}" --show-bin-path)/RecoveryProbe"
    /usr/bin/file "$BINARY" > "$RUN/$architecture/binary.txt"
    /usr/bin/otool -l "$BINARY" > "$RUN/$architecture/load-commands.txt"
    /usr/bin/otool -L "$BINARY" > "$RUN/$architecture/linkage.txt"
    cat "$RUN/$architecture/binary.txt"
done
