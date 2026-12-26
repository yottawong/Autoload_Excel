#!/bin/zsh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BUILD_DIR="$SCRIPT_DIR/build"
APP_BUNDLE="$BUILD_DIR/AutoLoadExcel.app"
WORKFLOW_BUNDLE="$BUILD_DIR/AutoLoad Excel.workflow"
MODULE_CACHE="/tmp/autoload-excel-swift-cache"

mkdir -p "$BUILD_DIR" "$MODULE_CACHE"

echo "[1/3] Compiling native Swift binary (optimized, zero external deps)..."
swiftc \
    -O \
    -whole-module-optimization \
    -parse-as-library \
    -module-cache-path "$MODULE_CACHE" \
    -framework Foundation \
    -framework AppKit \
    -framework CoreServices \
    -framework CryptoKit \
    "$SCRIPT_DIR"/Sources/*.swift \
    -o "$BUILD_DIR/autoload-excel"

echo "[2/3] Packaging AutoLoadExcel.app bundle..."
if [ ! -f "$SCRIPT_DIR/Resources/AppIcon.icns" ]; then
    swift -module-cache-path "$MODULE_CACHE" "$SCRIPT_DIR/Resources/generate_icon.swift" "$SCRIPT_DIR/Resources/AppIcon.icns"
fi
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"
# Keep local symbols in the standalone build for profiling, omit them from the shipped app.
strip -x -o "$APP_BUNDLE/Contents/MacOS/autoload-excel" "$BUILD_DIR/autoload-excel"
chmod +x "$APP_BUNDLE/Contents/MacOS/autoload-excel"
cp "$SCRIPT_DIR/Resources/AppInfo.plist" "$APP_BUNDLE/Contents/Info.plist"
cp "$SCRIPT_DIR/Resources/AppIcon.icns" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"

# Ad-hoc code signing ensures macOS TCC remembers Microsoft Excel Automation permission stably.
codesign --force --deep --sign - --identifier "com.autoload-excel.agent" "$APP_BUNDLE" >/dev/null 2>&1 || true

echo "[3/3] Generating macOS Finder Quick Action bundle..."
python3 "$SCRIPT_DIR/Resources/generate_quick_action.py" "$WORKFLOW_BUNDLE" "$APP_BUNDLE"
plutil -lint "$APP_BUNDLE/Contents/Info.plist"
plutil -lint "$WORKFLOW_BUNDLE/Contents/Info.plist"
plutil -lint "$WORKFLOW_BUNDLE/Contents/document.wflow"

echo "Build complete:"
echo "  App bundle:   $APP_BUNDLE"
echo "  Quick Action: $WORKFLOW_BUNDLE"
