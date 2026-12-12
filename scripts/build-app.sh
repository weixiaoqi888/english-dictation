#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
RUN="$(mktemp -d "$ROOT/evidence/b3-app-XXXXXX")"
trap 'result=$?; printf "EXIT_CODE=%s\n" "$result" >> "$RUN/exit-status.txt"' EXIT
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
SWIFT="$DEVELOPER_DIR/Toolchains/XcodeDefault.xctoolchain/usr/bin/swift"
export CLANG_MODULE_CACHE_PATH="$RUN/ModuleCache"
export SWIFTPM_MODULECACHE_OVERRIDE="$RUN/ModuleCache"
FLAGS=(--package-path "$ROOT" --scratch-path "$RUN/build" --cache-path "$RUN/cache" --config-path "$RUN/config" --security-path "$RUN/security" --disable-automatic-resolution)
printf 'Evidence: %s\n' "$RUN"
status=0
"$SWIFT" build "${FLAGS[@]}" --product EnglishDictation > "$RUN/build.log" 2>&1 || status=$?
cat "$RUN/build.log"
printf 'BUILD_EXIT_CODE=%s\n' "$status" > "$RUN/exit-status.txt"
if [ "$status" -ne 0 ]; then exit "$status"; fi
BIN="$("$SWIFT" build "${FLAGS[@]}" --show-bin-path)"
APP="$RUN/English Dictation.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$ROOT/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
cp "$BIN/EnglishDictation" "$APP/Contents/MacOS/"
# App bundles resolve SwiftPM resources through Bundle.main.resourceURL.
for bundle in "$BIN/"*.bundle; do
    if [ -d "$bundle" ]; then cp -R "$bundle" "$APP/Contents/Resources/"; fi
done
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
<key>CFBundleVersion</key><string>301</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
plutil -lint "$APP/Contents/Info.plist" | tee "$RUN/bundle-validation.txt"
cmp "$ROOT/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
file "$APP/Contents/MacOS/EnglishDictation" | tee -a "$RUN/bundle-validation.txt"
for migration in 001_initial 002_import_and_library_metadata; do
    cmp "$ROOT/Sources/DictationPersistence/Migrations/$migration.sql" "$APP/Contents/Resources/EnglishDictationCore_DictationPersistence.bundle/Contents/Resources/Migrations/$migration.sql"
done
printf 'Migration resource bytes verified\n' >> "$RUN/bundle-validation.txt"
printf 'APP=%s\n' "$APP"
