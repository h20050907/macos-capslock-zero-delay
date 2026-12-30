#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
HOST_ID="$(scutil --get LocalHostName 2>/dev/null || hostname -s)"
BACKUP_DIR="${PROJECT_DIR}/backup/${HOST_ID}"
BIN_DIR="${HOME}/.local/bin"
BIN_PATH="${BIN_DIR}/capslock-guard"
LAUNCH_AGENTS_DIR="${HOME}/Library/LaunchAgents"
LOG_DIR="${HOME}/Library/Logs"
LOG_PATH="${LOG_DIR}/capslock-guard.log"
UID_NUM="$(id -u)"

OLD_LABEL="com.user.capslockdelay"
OLD_PLIST="${LAUNCH_AGENTS_DIR}/${OLD_LABEL}.plist"
NEW_LABEL="com.user.capslockguard"
NEW_PLIST="${LAUNCH_AGENTS_DIR}/${NEW_LABEL}.plist"
HOTKEY_BACKUP="${BACKUP_DIR}/com.apple.symbolichotkeys.plist"

mkdir -p "${BACKUP_DIR}" "${BIN_DIR}" "${LAUNCH_AGENTS_DIR}" "${LOG_DIR}"

echo "[1/7] 備份系統快捷鍵設定與舊版 LaunchAgent..."
if [[ ! -f "${HOTKEY_BACKUP}" ]]; then
    defaults export com.apple.symbolichotkeys "${HOTKEY_BACKUP}"
    echo "  已備份 com.apple.symbolichotkeys 至: ${HOTKEY_BACKUP}"
fi
if [[ -f "${OLD_PLIST}" && ! -f "${BACKUP_DIR}/${OLD_LABEL}.plist" ]]; then
    cp -p "${OLD_PLIST}" "${BACKUP_DIR}/${OLD_LABEL}.plist"
fi
launchctl bootout "gui/${UID_NUM}/${OLD_LABEL}" 2>/dev/null || true
rm -f "${OLD_PLIST}"

echo "[2/7] 關閉原生 Caps Lock 切換 (TISRomanSwitchState=0) 以徹底繞過 BLE LED 同步阻塞..."
defaults write NSGlobalDomain TISRomanSwitchState -int 0
defaults write NSGlobalDomain AppleCapsLockDelayOverrideDurationForLanguageSwitch -int 0
OLD_HIS_PID="$(pgrep -x com.apple.hiservices-xpcservice 2>/dev/null || true)"
if [[ -n "${OLD_HIS_PID}" ]]; then
    if pkill -9 -x com.apple.hiservices-xpcservice 2>/dev/null; then
        echo "  已強制重啟 com.apple.hiservices-xpcservice (舊 PID: ${OLD_HIS_PID})，macOS 會在下次呼叫時自動重建並載入新設定。"
    else
        echo "  ⚠️ 無法結束 com.apple.hiservices-xpcservice (PID: ${OLD_HIS_PID})，請重新登入或重開機使設定生效。"
    fi
fi

echo "[3/7] 綁定系統 Symbolic Hotkey 60 (選擇上一個輸入法) -> F18 (keycode=79, char=65535, mod=0)..."
defaults write com.apple.symbolichotkeys AppleSymbolicHotKeys -dict-add 60 \
    '<dict><key>enabled</key><true/><key>value</key><dict><key>parameters</key><array><integer>65535</integer><integer>79</integer><integer>0</integer></array><key>type</key><string>standard</string></dict></dict>'

echo "[4/7] 套用系統快捷鍵設定 (activateSettings -u)..."
/System/Library/PrivateFrameworks/SystemAdministration.framework/Resources/activateSettings -u

echo "[5/7] 安裝 capslock-guard 至本機 APFS (${BIN_PATH})..."
if xcode-select -p >/dev/null 2>&1 && command -v swiftc >/dev/null 2>&1; then
    echo "  偵測到 Xcode CLT，從原始碼即時編譯..."
    swiftc -O -swift-version 5 -framework Cocoa -framework IOKit \
        "${PROJECT_DIR}/src/capslock-guard.swift" -o "${BIN_PATH}"
    chmod 755 "${BIN_PATH}"
elif [[ -f "${PROJECT_DIR}/dist/capslock-guard" ]] && file "${PROJECT_DIR}/dist/capslock-guard" 2>/dev/null | grep -qw "$(uname -m)"; then
    echo "  未安裝 Xcode CLT，改用預編譯執行檔 (dist/capslock-guard)..."
    cp -f "${PROJECT_DIR}/dist/capslock-guard" "${BIN_PATH}"
    chmod 755 "${BIN_PATH}"
    xattr -dr com.apple.quarantine "${BIN_PATH}" 2>/dev/null || true
    codesign -f -s - "${BIN_PATH}" >/dev/null 2>&1 || true
else
    echo "❌ 找不到可用的 swiftc (Xcode CLT)，且 dist/capslock-guard 不支援目前架構 ($(uname -m))。" >&2
    echo "   請執行 scripts/standalone-paste-tier1.sh 或安裝 Xcode Command Line Tools (xcode-select --install)。" >&2
    exit 1
fi

echo "[6/7] 安裝並啟動 LaunchAgent (${NEW_LABEL}, --mode f18)..."
launchctl bootout "gui/${UID_NUM}/${NEW_LABEL}" 2>/dev/null || true

cat > "${NEW_PLIST}" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>${NEW_LABEL}</string>
    <key>ProgramArguments</key>
    <array>
        <string>${BIN_PATH}</string>
        <string>--mode</string>
        <string>f18</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>StandardOutPath</key>
    <string>${LOG_PATH}</string>
    <key>StandardErrorPath</key>
    <string>${LOG_PATH}</string>
</dict>
</plist>
EOF

launchctl bootstrap "gui/${UID_NUM}" "${NEW_PLIST}"
"${BIN_PATH}" --mode f18 --once

echo "[7/7] 驗證狀態..."
sleep 1
"${SCRIPT_DIR}/diagnose.sh"

cat <<EOF

✅ Tier 2A (零 BLE 阻塞 F18 重映射 + 系統快捷鍵，零額外權限) 已完成！
   - 輕按 Caps Lock (硬體映射為 F18) 即可 < 5ms 切換 ABC <-> 注音，完全不寫入 BLE Caps Lock LED。
   - 若還想要「長按 Caps Lock 切換真正的大寫鎖定 (ALL CAPS)」(Tier 2B)，可編譯並執行選配的 CGEventTap 切換器：
       swiftc -O -swift-version 5 -framework Cocoa -framework Carbon -framework IOKit \\
         "${PROJECT_DIR}/src/capslock-f18-switcher.swift" -o "${BIN_DIR}/capslock-f18-switcher"
       "${BIN_DIR}/capslock-f18-switcher" --prompt
     （需於「系統設定 -> 隱私權與安全性 -> 輔助使用」授權後即可生效）
   - 若要還原回 Tier 1 或系統預設，請執行:
       "${SCRIPT_DIR}/install-tier1-native.sh"  或  "${SCRIPT_DIR}/uninstall.sh"
EOF
