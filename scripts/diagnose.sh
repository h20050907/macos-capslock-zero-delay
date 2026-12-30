#!/usr/bin/env bash
set -euo pipefail

echo "=========================================="
echo " macOS Caps Lock Delay 診斷工具"
echo "=========================================="
echo "系統版本: $(sw_vers -productName) $(sw_vers -productVersion) ($(sw_vers -buildVersion)) / $(uname -m)"
echo

echo "--- [1] NSGlobalDomain 與 hiservices-xpcservice 狀態 ---"
printf "TISRomanSwitchState: "
defaults read NSGlobalDomain TISRomanSwitchState 2>/dev/null || echo "(unset)"
printf "AppleCapsLockDelayOverrideDurationForLanguageSwitch: "
defaults read NSGlobalDomain AppleCapsLockDelayOverrideDurationForLanguageSwitch 2>/dev/null || echo "(unset -> hiservices-xpcservice 會覆寫為 -1!)"
HIS_PIDS="$(pgrep -x com.apple.hiservices-xpcservice 2>/dev/null || true)"
if [[ -n "${HIS_PIDS}" ]]; then
    echo "com.apple.hiservices-xpcservice 執行中："
    ps -o pid,lstart,comm -p "${HIS_PIDS}" | sed 's/^/  /'
else
    echo "com.apple.hiservices-xpcservice 目前未啟動（將於下次使用輸入法時以最新設定啟動）"
fi
echo

echo "--- [2] hidutil 目前查詢 (所有鍵盤 PrimaryUsagePage=1, PrimaryUsage=6) ---"
echo "[CapsLockDelayOverride]"
hidutil property --matching '{"PrimaryUsagePage":1,"PrimaryUsage":6}' --get CapsLockDelayOverride || true
echo "[UserKeyMapping]"
hidutil property --matching '{"PrimaryUsagePage":1,"PrimaryUsage":6}' --get UserKeyMapping || true
echo

echo "--- [3] IORegistry 鍵盤 HIDEventServiceProperties (驅動層屬性快照；注意 CapsLockDelay 為驅動預設值，實際生效值由 WindowServer IOHIDKeyboardFilter 記憶體持有，請以 CapsLockDelayOverride=0 與上方 hiservices 狀態為準) ---"
if (command -v python3 >/dev/null 2>&1 && [[ "$(command -v python3)" != "/usr/bin/python3" ]]) || xcode-select -p >/dev/null 2>&1; then
python3 - <<'PY'
import plistlib
import subprocess

raw = subprocess.check_output(["ioreg", "-a", "-r", "-c", "IOHIDEventService"])
data = plistlib.loads(raw)

def walk(node):
    if isinstance(node, list):
        for item in node:
            walk(item)
    elif isinstance(node, dict):
        if node.get("PrimaryUsagePage") == 1 and node.get("PrimaryUsage") == 6:
            props = node.get("HIDEventServiceProperties", {})
            print(f"Product: {node.get('Product')!r}")
            print(f"  IORegistryEntryID     : {hex(node.get('IORegistryEntryID', 0))}")
            print(f"  Transport             : {node.get('Transport')}")
            print(f"  IOObjectClass         : {node.get('IOObjectClass')}")
            print(f"  CapsLockDelay         : {props.get('CapsLockDelay', '(null)')}")
            print(f"  CapsLockDelayOverride : {props.get('CapsLockDelayOverride', '(null)')}")
            print(f"  HIDCapsLockLED        : {props.get('HIDCapsLockLED', '(null)')}")
            print(f"  HIDCapsLockState      : {props.get('HIDCapsLockState', '(null)')}")
            print(f"  UserKeyMapping pairs  : {len(props.get('HIDKeyboardModifierMappingPairs', []))}")
        for child in node.get("IORegistryEntryChildren", []):
            walk(child)

walk(data)
PY
else
    echo "  (未安裝 Xcode CLT / python3，略過 ioreg plist 詳細解析，上方 hidutil 查詢已覆蓋 CapsLockDelayOverride)"
fi
echo

echo "--- [4] LaunchAgent 狀態 ---"
UID_NUM="$(id -u)"
for label in com.user.capslockdelay com.user.capslockguard com.user.capslockf18switcher; do
    plist="$HOME/Library/LaunchAgents/${label}.plist"
    printf "%-30s plist=%s  " "$label" "$([[ -f "$plist" ]] && echo "exists" || echo "absent")"
    if launchctl print "gui/${UID_NUM}/${label}" >/dev/null 2>&1; then
        state_line="$(launchctl print "gui/${UID_NUM}/${label}" 2>/dev/null | grep -E '^\s*state =' | head -n 1 | xargs)"
        runs_line="$(launchctl print "gui/${UID_NUM}/${label}" 2>/dev/null | grep -E '^\s*runs =' | head -n 1 | xargs)"
        echo "loaded (${state_line:-unknown}, ${runs_line:-runs=?})"
    else
        echo "not loaded"
    fi
done
echo

echo "--- [5] 最近 2 分鐘 IOHIDKeyboardFilter / Event latency 紀錄 ---"
/usr/bin/log show --last 2m --info --predicate 'subsystem == "com.apple.iohid" AND (eventMessage CONTAINS[c] "Set capslock state" OR eventMessage CONTAINS[c] "updateCapslockLED" OR (eventMessage CONTAINS[c] "Event latency" AND eventMessage CONTAINS[c] "type:3"))' 2>/dev/null | tail -n 25 || true
