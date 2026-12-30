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

mkdir -p "${BACKUP_DIR}" "${BIN_DIR}" "${LAUNCH_AGENTS_DIR}" "${LOG_DIR}"

echo "[1/6] 備份並停用舊的 10 秒輪詢 LaunchAgent (${OLD_LABEL})..."
if [[ -f "${OLD_PLIST}" ]]; then
    if [[ ! -f "${BACKUP_DIR}/${OLD_LABEL}.plist" ]]; then
        cp -p "${OLD_PLIST}" "${BACKUP_DIR}/${OLD_LABEL}.plist"
        echo "  已備份至: ${BACKUP_DIR}/${OLD_LABEL}.plist"
    fi
fi
launchctl bootout "gui/${UID_NUM}/${OLD_LABEL}" 2>/dev/null || true
rm -f "${OLD_PLIST}"

echo "[2/6] 設定 NSGlobalDomain 隱藏鍵值，阻止 hiservices-xpcservice 覆寫回 -1..."
defaults write NSGlobalDomain AppleCapsLockDelayOverrideDurationForLanguageSwitch -int 0
defaults write NSGlobalDomain TISRomanSwitchState -int 1

echo "[3/6] 重啟 com.apple.hiservices-xpcservice 使設定立即生效..."
OLD_HIS_PID="$(pgrep -x com.apple.hiservices-xpcservice 2>/dev/null || true)"
if [[ -n "${OLD_HIS_PID}" ]]; then
    if pkill -9 -x com.apple.hiservices-xpcservice 2>/dev/null; then
        echo "  已強制重啟 com.apple.hiservices-xpcservice (舊 PID: ${OLD_HIS_PID})，macOS 會在下次呼叫時自動重建並載入新設定。"
    else
        echo "  ⚠️ 無法結束 com.apple.hiservices-xpcservice (PID: ${OLD_HIS_PID})，請重新登入或重開機使設定生效。"
    fi
fi

echo "[4/6] 安裝事件驅動守護程式至本機 APFS (${BIN_PATH})..."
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

# 確保未殘留 Tier 2 的 UserKeyMapping（若從 Tier 2 切回 Tier 1）
hidutil property --matching '{"PrimaryUsagePage":1,"PrimaryUsage":6}' --set '{"UserKeyMapping":[]}' >/dev/null

echo "[5/6] 安裝並啟動 LaunchAgent (${NEW_LABEL}, --mode native)..."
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
        <string>native</string>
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
"${BIN_PATH}" --mode native --once

echo "[6/6] 驗證系統狀態..."
sleep 1
"${SCRIPT_DIR}/diagnose.sh"

echo
echo "✅ Tier 1 (純原生零延遲修正、零權限) 已完成套用！"
echo "   日誌位置: ${LOG_PATH}"
