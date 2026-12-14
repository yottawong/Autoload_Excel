#!/bin/zsh
set -euo pipefail

USER_APPS="$HOME/Applications"
USER_SERVICES="$HOME/Library/Services"
USER_BIN="$HOME/.local/bin"

echo "Stopping running AutoLoad Excel daemon (if any)..."
if [ -x "$USER_APPS/AutoLoadExcel.app/Contents/MacOS/autoload-excel" ]; then
    "$USER_APPS/AutoLoadExcel.app/Contents/MacOS/autoload-excel" stop >/dev/null 2>&1 || true
fi

echo "Removing installed bundles and caches..."
rm -rf "$USER_APPS/AutoLoadExcel.app"
rm -rf "$USER_SERVICES/AutoLoad Excel.workflow"
rm -f "$USER_BIN/autoload-excel"
rm -rf "$HOME/Library/Caches/com.autoload-excel.agent"

/System/Library/CoreServices/pbs -flush >/dev/null 2>&1 || true
/System/Library/CoreServices/pbs -update >/dev/null 2>&1 || true

echo "✅ AutoLoad Excel 已彻底卸载并清理完成。"
