#!/bin/zsh
set -euo pipefail

PROJECT_DIR="${0:A:h}"
BUILD_DIR="$PROJECT_DIR/.build"
STAGING_DIR="$(mktemp -d /tmp/deskweave-app.XXXXXX)"
APP_DIR="$STAGING_DIR/PadWire.app"
OUTPUT_APP_DIR="$PROJECT_DIR/dist/PadWire.app"
CONTENTS_DIR="$APP_DIR/Contents"
MODULE_CACHE_DIR="$BUILD_DIR/module-cache"

cd "$PROJECT_DIR"
mkdir -p "$MODULE_CACHE_DIR"
CLANG_MODULE_CACHE_PATH="$MODULE_CACHE_DIR" \
SWIFTPM_MODULECACHE_OVERRIDE="$MODULE_CACHE_DIR" \
    swift build -c debug --product DeskWeaveMac --scratch-path "$BUILD_DIR" --disable-sandbox --jobs 1

mkdir -p "$CONTENTS_DIR/MacOS" "$CONTENTS_DIR/Resources"
cp "$BUILD_DIR/debug/DeskWeaveMac" "$CONTENTS_DIR/MacOS/DeskWeaveMac"
cp "$PROJECT_DIR/Resources/Info.plist" "$CONTENTS_DIR/Info.plist"
cp "$PROJECT_DIR/Resources/PadWire.icns" "$CONTENTS_DIR/Resources/PadWire.icns"
cp "$PROJECT_DIR/Resources/PadWireMenu.png" "$CONTENTS_DIR/Resources/PadWireMenu.png"
cp "$PROJECT_DIR/Native/BORINGSSL-LICENSE.txt" "$CONTENTS_DIR/Resources/BORINGSSL-LICENSE.txt"
ADB_SOURCE="${PADWIRE_ADB_PATH:-$(command -v adb || true)}"
APK_SOURCE="${PADWIRE_APK_PATH:-$PROJECT_DIR/../../release/PadWire-0.5.3-debug.apk}"
if [[ -z "$ADB_SOURCE" || ! -x "$ADB_SOURCE" ]]; then
    echo "Set PADWIRE_ADB_PATH to the Android SDK Platform Tools adb executable." >&2
    exit 1
fi
if [[ ! -f "$APK_SOURCE" ]]; then
    echo "Build the Android APK first and set PADWIRE_APK_PATH to it." >&2
    exit 1
fi
cp "$ADB_SOURCE" "$CONTENTS_DIR/Resources/adb"
if [[ -f "${ADB_SOURCE:h}/NOTICE.txt" ]]; then
    cp "${ADB_SOURCE:h}/NOTICE.txt" "$CONTENTS_DIR/Resources/ADB-NOTICE.txt"
fi
cp "$APK_SOURCE" "$CONTENTS_DIR/Resources/PadWire.apk"
chmod 755 "$CONTENTS_DIR/Resources/adb"
xattr -cr "$APP_DIR"
BUNDLE_ID=$(plutil -extract CFBundleIdentifier raw "$CONTENTS_DIR/Info.plist")
DESIGNATED_REQUIREMENT="=designated => identifier \"$BUNDLE_ID\""
codesign \
    --force \
    --deep \
    --sign - \
    --requirements "$DESIGNATED_REQUIREMENT" \
    "$APP_DIR"
# Documents may be backed by a File Provider that reattaches Finder metadata
# immediately after signing. These attributes are not part of the app and make
# strict signature verification fail, so remove only those bundle attributes.
xattr -d com.apple.FinderInfo "$APP_DIR" 2>/dev/null || true
xattr -d 'com.apple.fileprovider.fpfs#P' "$APP_DIR" 2>/dev/null || true

mkdir -p "$PROJECT_DIR/dist"
rm -rf "$OUTPUT_APP_DIR"
ditto "$APP_DIR" "$OUTPUT_APP_DIR"
xattr -d com.apple.FinderInfo "$OUTPUT_APP_DIR" 2>/dev/null || true
xattr -d 'com.apple.fileprovider.fpfs#P' "$OUTPUT_APP_DIR" 2>/dev/null || true

echo "$OUTPUT_APP_DIR"
