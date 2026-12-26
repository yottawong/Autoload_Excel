#!/bin/zsh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
BIN="$REPO_DIR/build/AutoLoadExcel.app/Contents/MacOS/autoload-excel"
if [ ! -x "$BIN" ]; then
    BIN="$REPO_DIR/build/autoload-excel"
fi
WORKFLOW="$REPO_DIR/build/AutoLoad Excel.workflow"

if [ ! -x "$BIN" ] || [ ! -d "$WORKFLOW" ]; then
    echo "Build artifacts not found; running build.sh first..."
    "$REPO_DIR/build.sh"
    BIN="$REPO_DIR/build/AutoLoadExcel.app/Contents/MacOS/autoload-excel"
fi

TEST_ROOT="$(mktemp -d /tmp/autoload-excel-test.XXXXXX)"
RUNTIME_DIR="$TEST_ROOT/run"
DATA_DIR="$TEST_ROOT/data"
LOG_FILE="$TEST_ROOT/test.log"
mkdir -p "$RUNTIME_DIR" "$DATA_DIR"

export AUTOLOAD_EXCEL_RUNTIME_DIR="$RUNTIME_DIR"
export AUTOLOAD_EXCEL_LOG_PATH="$LOG_FILE"
export AUTOLOAD_EXCEL_DRY_RUN=1
export AUTOLOAD_EXCEL_DIRECT_SPAWN=1
export AUTOLOAD_EXCEL_DEBOUNCE_MS=200
export AUTOLOAD_EXCEL_FS_LATENCY_MS=50
export AUTOLOAD_EXCEL_DEBUG=1

cleanup() {
    "$BIN" stop >/dev/null 2>&1 || true
    rm -rf "$TEST_ROOT"
}
trap cleanup EXIT

fail() {
    echo "❌ FAIL: $1"
    echo "--- Test Log ---"
    cat "$LOG_FILE" 2>/dev/null || true
    exit 1
}

pass() {
    echo "✅ PASS: $1"
}

make_valid_xlsx() {
    python3 - "$1" "$2" <<'PY'
import sys, zipfile
path, payload = sys.argv[1], sys.argv[2]
with zipfile.ZipFile(path, "w", compression=zipfile.ZIP_DEFLATED) as zf:
    zf.writestr("[Content_Types].xml", '<?xml version="1.0"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"></Types>')
    zf.writestr("xl/workbook.xml", f"<workbook><payload>{payload}</payload></workbook>")
PY
}

get_reload_count() {
    local target="$1"
    "$BIN" status | python3 -c '
import sys, re
target = sys.argv[1]
lines = sys.stdin.read().splitlines()
for i, line in enumerate(lines):
    if target in line and i + 1 < len(lines):
        m = re.search(r"刷新次数:\s*(\d+)", lines[i + 1])
        if m:
            print(m.group(1))
            sys.exit(0)
print("-1")
' "$target"
}

wait_for_reload_count() {
    local target="$1"
    local expected="$2"
    local c=""
    for _ in {1..30}; do
        c="$(get_reload_count "$target")"
        if [ "$c" = "$expected" ]; then
            return 0
        fi
        sleep 0.15
    done
    local actual
    actual="$(get_reload_count "$target")"
    fail "Expected reload count $expected for $target, got $actual"
}

echo "=== AutoLoad Excel Automated Test Suite ==="

# 1. Verify bundle plists & embedded Microsoft Excel AppleScript syntax
plutil -lint "$REPO_DIR/Resources/AppInfo.plist" >/dev/null
plutil -lint "$WORKFLOW/Contents/Info.plist" >/dev/null
plutil -lint "$WORKFLOW/Contents/document.wflow" >/dev/null
python3 - "$REPO_DIR/Sources/ExcelBridge.swift" "$TEST_ROOT/excel.applescript" "$TEST_ROOT/excel.scpt" <<'PY'
import re, subprocess, sys
src = open(sys.argv[1]).read()
m = re.search(r'private static let appleScriptSource = #"""\n(.*?)\n"""#', src, re.S)
assert m, "appleScriptSource not found"
open(sys.argv[2], "w").write(m.group(1))
r = subprocess.run(["osacompile", "-o", sys.argv[3], sys.argv[2]], capture_output=True, text=True)
if r.returncode != 0:
    print(r.stderr, file=sys.stderr)
    sys.exit(r.returncode)
PY
pass "Bundle plists, Quick Action wflow, and Excel AppleScript dictionary compilation valid"

# Exercise cancellation and Apple event list parsing without starting Excel.
swiftc -parse-as-library -module-cache-path /tmp/autoload-excel-swift-cache \
    "$REPO_DIR"/Sources/{ExcelBridge,FileStability,Models,Logger}.swift \
    "$SCRIPT_DIR/ResourceChecks.swift" -o "$TEST_ROOT/checks"
"$TEST_ROOT/checks" "$TEST_ROOT"

# 2. Create initial valid xlsx and start watching
XLSX="$DATA_DIR/report.xlsx"
make_valid_xlsx "$XLSX" "version-1"
"$BIN" open "$XLSX" >/dev/null
STATUS_OUT="$("$BIN" status)"
echo "$STATUS_OUT" | grep -q "report.xlsx" || fail "report.xlsx not listed in status"
pass "Daemon started on-demand and began watching report.xlsx"

# Verify memory footprint is low (< 40 MB)
MEM_MB="$(echo "$STATUS_OUT" | python3 -c 'import sys,re; m=re.search(r"物理内存:\s*([0-9.]+)\s*MB", sys.stdin.read()); print(m.group(1) if m else "999")')"
python3 -c "import sys; sys.exit(0 if float('$MEM_MB') < 40.0 else 1)" || fail "Memory footprint too high: ${MEM_MB} MB"
pass "Low physical memory footprint verified (${MEM_MB} MB)"

# 3. Update during startup, then repeat watch without absorbing the new contents.
make_valid_xlsx "$XLSX" "version-2-inplace"
"$BIN" watch "$XLSX" "$XLSX" >/dev/null
wait_for_reload_count "report.xlsx" 1
pass "Immediate in-place overwrite survived duplicate registration and triggered reload #1"

# Wait past 1.5s post-reload suppression window
sleep 1.8

# 4. Test partial/corrupt ZIP write (must NOT trigger reload until valid EOCD arrives)
python3 -c "open('$XLSX', 'wb').write(b'PK\x03\x04partial-truncated-bytes-no-eocd')"
sleep 0.8
COUNT_AFTER_PARTIAL="$(get_reload_count "report.xlsx")"
[ "$COUNT_AFTER_PARTIAL" = "1" ] || fail "Partial ZIP falsely triggered reload (count=$COUNT_AFTER_PARTIAL)"
pass "Partial/truncated .xlsx write safely held back (no premature reload)"

# Finish valid write -> should now reload #2
make_valid_xlsx "$XLSX" "version-3-complete"
wait_for_reload_count "report.xlsx" 2
pass "Completed .xlsx write triggered reload #2"

# 5. Test atomic replace during the 1.5s post-reload window (write temp file + os.replace -> changes inode!)
python3 - "$XLSX" "$DATA_DIR/report.xlsx.tmp" <<'PY'
import os, sys, zipfile
dst, tmp = sys.argv[1], sys.argv[2]
with zipfile.ZipFile(tmp, "w", compression=zipfile.ZIP_DEFLATED) as zf:
    zf.writestr("[Content_Types].xml", '<?xml version="1.0"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"></Types>')
    zf.writestr("xl/workbook.xml", "<workbook><payload>version-4-atomic-rename</payload></workbook>")
os.replace(tmp, dst)
PY
wait_for_reload_count "report.xlsx" 3
pass "Atomic rename/replace (new inode) caught by parent FSEvents -> reload #3"

sleep 1.8

# 6. Test identical-content rewrite (SHA-256 deduplication must skip reload)
cp "$XLSX" "$DATA_DIR/copy.tmp"
cp "$DATA_DIR/copy.tmp" "$XLSX"
rm -f "$DATA_DIR/copy.tmp"
sleep 0.8
COUNT_AFTER_NOOP="$(get_reload_count "report.xlsx")"
[ "$COUNT_AFTER_NOOP" = "3" ] || fail "Identical content falsely triggered reload (count=$COUNT_AFTER_NOOP)"
pass "Identical-content touch/rewrite skipped by SHA-256 deduplication"

# 7. Test Excel Cmd+S safe-save filter (.sb- sibling suppresses self-reload)
touch "$DATA_DIR/report.xlsx.sb-1234abcd-ef56"
make_valid_xlsx "$XLSX" "version-5-excel-self-save"
rm -f "$DATA_DIR/report.xlsx.sb-1234abcd-ef56"
sleep 0.8
COUNT_AFTER_SELFSAVE="$(get_reload_count "report.xlsx")"
[ "$COUNT_AFTER_SELFSAVE" = "3" ] || fail "Excel safe-save falsely triggered self-reload (count=$COUNT_AFTER_SELFSAVE)"
pass "Microsoft Excel Cmd+S safe-save sibling filtered without self-reload"

# The next external edit must not inherit the previous safe-save marker.
make_valid_xlsx "$XLSX" "external-after-save"
wait_for_reload_count "report.xlsx" 4
pass "External edit immediately after safe-save reloaded"

# 8. Test Chinese & spaces filename + CSV file in parallel
CN_XLSX="$DATA_DIR/2026年 财务报表 (AI版).xlsx"
CSV_FILE="$DATA_DIR/metrics.csv"
make_valid_xlsx "$CN_XLSX" "cn-v1"
printf "col1,col2\n1,2\n" > "$CSV_FILE"
"$BIN" open "$CN_XLSX" "$CSV_FILE" >/dev/null
sleep 2.2
make_valid_xlsx "$CN_XLSX" "cn-v2"
printf "col1,col2\n1,2\n3,4\n" > "$CSV_FILE"
wait_for_reload_count "2026年 财务报表 (AI版).xlsx" 1
wait_for_reload_count "metrics.csv" 1
pass "Chinese/space filenames and .csv streaming writes both reloaded accurately"

# 9. Exercise the ZIP fallback scan, including the largest legal comment and a false signature.
python3 - "$XLSX" <<'PY'
import sys, zipfile
with zipfile.ZipFile(sys.argv[1], "a") as zf:
    zf.comment = b"PK\x05\x06" + b"z" * 65531
PY
wait_for_reload_count "report.xlsx" 5
pass "ZIP with a 65535-byte comment and embedded EOCD signature reloaded"

# 10. Observe a shortened Office lock name, then verify removal returns to lockless mode.
LOCK="$DATA_DIR/~\$trics.csv"
touch "$LOCK"
sleep 0.6
"$BIN" status | grep -A1 'metrics.csv' | grep -q '锁文件零轮询' || fail "Shortened lock file not observed"
rm -f "$LOCK"
sleep 2.1
"$BIN" status | grep -A1 'metrics.csv' | grep -q '低功耗事件驱动' || fail "Lockless mode not restored"
pass "Excel lock creation and removal tracked correctly"

# 11. Exercise concurrent settling, multi-chunk hashing, unrelated events and cancellation.
python3 - "$BIN" "$DATA_DIR" "$LOG_FILE" <<'PY'
from pathlib import Path
import subprocess, sys, time

binary, folder, log = sys.argv[1], Path(sys.argv[2]), Path(sys.argv[3])
batch = [folder / f"batch-{i:02}.csv" for i in range(20)]
cancel = folder / "cancel.csv"
prefix = "1,2\n" * 32768
for f in batch + [cancel]:
    f.write_text(prefix + "3,4\n")

def cli(*args):
    return subprocess.check_output([binary, *args], text=True)

cli("watch", *batch, cancel)
time.sleep(2.2)
for i in range(250):
    (folder / f"unrelated-{i}.tmp").touch()
cancel.write_text("0,0\n")
cli("unwatch", cancel)
start = time.monotonic()
for i, f in enumerate(batch):
    f.write_text(prefix + "5,6\n" if i else "")
while time.monotonic() - start < 6:
    if log.read_text().count("Reload #1 complete for batch-") == len(batch):
        break
    time.sleep(0.05)
elapsed = time.monotonic() - start
time.sleep(0.5)
lines = log.read_text().splitlines()
assert not any("reloadWorkbook:" in line and "cancel.csv" in line for line in lines)
for f in batch:
    assert sum("reloadWorkbook:" in line and f.name in line for line in lines) == 1, f
print(f"20 simulated CSV reloads in {elapsed:.2f}s")
cli("unwatch", *batch)
PY
pass "Batch CSV updates reloaded once per file, canceled work did not reload"

# 12. Test unwatch all -> automatic daemon self-exit (zero idle footprint)
"$BIN" unwatch "$XLSX" "$CN_XLSX" "$CSV_FILE" >/dev/null
sleep 0.5
AFTER_UNWATCH="$("$BIN" status)"
echo "$AFTER_UNWATCH" | grep -q "当前未运行" || fail "Daemon did not auto-exit after unwatching all files: $AFTER_UNWATCH"
pass "Daemon auto-exited cleanly when all watched files were removed (0 MB / 0% CPU idle)"

echo ""
echo "🎉 All automated tests passed!"
