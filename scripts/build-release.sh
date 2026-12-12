#!/bin/bash
# Builds only; never launches the App or opens a learning database.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
mkdir -p "$ROOT/evidence"
RUN="$(mktemp -d "$ROOT/evidence/release-XXXXXX")"
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
SWIFT="$DEVELOPER_DIR/Toolchains/XcodeDefault.xctoolchain/usr/bin/swift"
export CLANG_MODULE_CACHE_PATH="$RUN/ModuleCache"
export SWIFTPM_MODULECACHE_OVERRIDE="$RUN/ModuleCache"
mkdir -p "$RUN/tmp"
export TMPDIR="$RUN/tmp/"
printf 'Evidence: %s\n' "$RUN"
trap 'result=$?; printf "EXIT_CODE=%s\n" "$result" >> "$RUN/status.txt"' EXIT
"$SWIFT" --version > "$RUN/toolchain.txt"
git -C "$ROOT" rev-parse HEAD > "$RUN/source-head.txt"
git -C "$ROOT" diff --binary > "$RUN/source.diff"
APP="$RUN/English Dictation.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$ROOT/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
for ARCH in arm64 x86_64; do
    # Remove build-machine debug paths at compile/link time, before signing.
    FLAGS=(--package-path "$ROOT" --scratch-path "$RUN/$ARCH/build" --cache-path "$RUN/$ARCH/cache" --config-path "$RUN/$ARCH/config" --security-path "$RUN/$ARCH/security" --disable-automatic-resolution --arch "$ARCH" -c release
        -Xswiftc -gnone
        -Xswiftc -file-prefix-map -Xswiftc "$ROOT=/source/english-dictation"
        -Xswiftc -debug-prefix-map -Xswiftc "$ROOT=/source/english-dictation"
        -Xcc "-ffile-prefix-map=$ROOT=/source/english-dictation"
        -Xlinker -S)
    mkdir -p "$RUN/$ARCH"
    "$SWIFT" build "${FLAGS[@]}" --product EnglishDictation > "$RUN/$ARCH/build.log" 2>&1
    BIN="$("$SWIFT" build "${FLAGS[@]}" --show-bin-path)"
    cp "$BIN/EnglishDictation" "$RUN/$ARCH/EnglishDictation"
    if [ "$ARCH" = arm64 ]; then
        for RESOURCE in "$BIN/"*.bundle; do
            [ ! -d "$RESOURCE" ] || cp -R "$RESOURCE" "$APP/Contents/Resources/"
        done
    fi
done
lipo -create "$RUN/arm64/EnglishDictation" "$RUN/x86_64/EnglishDictation" -output "$APP/Contents/MacOS/EnglishDictation"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>EnglishDictation</string>
<key>CFBundleIdentifier</key><string>org.englishdictation.app</string>
<key>CFBundleName</key><string>English Dictation</string>
<key>CFBundleIconFile</key><string>AppIcon.icns</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.1</string>
<key>CFBundleVersion</key><string>1101</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
plutil -lint "$APP/Contents/Info.plist" > "$RUN/validation.txt"
cmp "$ROOT/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
for MIGRATION in 001_initial 002_import_and_library_metadata; do
    cmp "$ROOT/Sources/DictationPersistence/Migrations/$MIGRATION.sql" "$APP/Contents/Resources/EnglishDictationCore_DictationPersistence.bundle/Contents/Resources/Migrations/$MIGRATION.sql"
done
codesign --force --sign - "$APP" >> "$RUN/validation.txt" 2>&1
codesign --verify --strict --verbose=2 "$APP" >> "$RUN/validation.txt" 2>&1
file "$APP/Contents/MacOS/EnglishDictation" >> "$RUN/validation.txt"
printf 'APP=%s\n' "$APP"
