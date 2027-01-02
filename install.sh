#!/bin/zsh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BUILD_DIR="$SCRIPT_DIR/build"
APP_SRC="$BUILD_DIR/AutoLoadExcel.app"
WORKFLOW_SRC="$BUILD_DIR/AutoLoad Excel.workflow"

USER_APPS="$HOME/Applications"
USER_SERVICES="$HOME/Library/Services"
USER_BIN="$HOME/.local/bin"

# Release archives contain the prebuilt app and workflow next to this installer.
if [ ! -f "$SCRIPT_DIR/build.sh" ]; then
    APP_SRC="$SCRIPT_DIR/AutoLoadExcel.app"
    WORKFLOW_SRC="$SCRIPT_DIR/AutoLoad Excel.workflow"
elif [ "${1:-}" != "--skip-build" ] || [ ! -d "$APP_SRC" ] || [ ! -d "$WORKFLOW_SRC" ]; then
    "$SCRIPT_DIR/build.sh"
fi

# Check the package before stopping or replacing an installed copy.
if [ ! -x "$APP_SRC/Contents/MacOS/autoload-excel" ]; then
    echo "安装包不完整，请重新下载并解压 AutoLoadExcel-macOS.zip。" >&2
    exit 1
fi
codesign --verify --deep --strict "$APP_SRC"
plutil -lint "$WORKFLOW_SRC/Contents/Info.plist" "$WORKFLOW_SRC/Contents/document.wflow"

# Stop any previously running AutoLoad Excel daemon before replacing binary
if [ -x "$USER_APPS/AutoLoadExcel.app/Contents/MacOS/autoload-excel" ]; then
    "$USER_APPS/AutoLoadExcel.app/Contents/MacOS/autoload-excel" stop >/dev/null 2>&1 || true
fi

echo "[Install 1/4] Installing AutoLoadExcel.app to $USER_APPS ..."
mkdir -p "$USER_APPS"
rm -rf "$USER_APPS/AutoLoadExcel.app"
cp -R "$APP_SRC" "$USER_APPS/AutoLoadExcel.app"

# Remove staging .app in build/ and unregister it so Finder "Open With" never shows duplicate entries
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
"$LSREGISTER" -u "$APP_SRC" >/dev/null 2>&1 || true
if [ "$APP_SRC" = "$BUILD_DIR/AutoLoadExcel.app" ]; then
    rm -rf "$APP_SRC"
fi
"$LSREGISTER" -f "$USER_APPS/AutoLoadExcel.app" >/dev/null 2>&1 || true
touch "$USER_APPS/AutoLoadExcel.app"

echo "[Install 2/4] Installing Finder Quick Action to $USER_SERVICES ..."
mkdir -p "$USER_SERVICES"
rm -rf "$USER_SERVICES/AutoLoad Excel.workflow"
cp -R "$WORKFLOW_SRC" "$USER_SERVICES/AutoLoad Excel.workflow"

echo "[Install 3/4] Installing CLI symlink to $USER_BIN/autoload-excel ..."
mkdir -p "$USER_BIN"
ln -sf "$USER_APPS/AutoLoadExcel.app/Contents/MacOS/autoload-excel" "$USER_BIN/autoload-excel"

echo "[Install 4/4] Refreshing macOS Services & Finder Quick Actions cache..."
/System/Library/CoreServices/pbs -flush >/dev/null 2>&1 || true
/System/Library/CoreServices/pbs -update >/dev/null 2>&1 || true

echo ""
echo "✅ AutoLoad Excel 安装完成！"
echo "  • App:          $USER_APPS/AutoLoadExcel.app"
echo "  • Quick Action: $USER_SERVICES/AutoLoad Excel.workflow"
echo "  • CLI:          $USER_BIN/autoload-excel"
echo ""
echo "使用方法:"
echo "  1. 在访达 (Finder) 中右键任意 Excel 文件 →「打开方式」→「AutoLoad Excel」"
echo "  2. 或选中文件后点击右侧预览栏底部的「AutoLoad Excel」，或右键 →「快速操作」→「AutoLoad Excel」"
echo "  3. 首次触发时，请在 macOS 弹窗中点击「好 / 允许」授权控制 Microsoft Excel"
