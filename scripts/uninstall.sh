#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
HOST_ID="$(scutil --get LocalHostName 2>/dev/null || hostname -s)"
BACKUP_DIR="${PROJECT_DIR}/backup/${HOST_ID}"
BIN_DIR="${HOME}/.local/bin"
LAUNCH_AGENTS_DIR="${HOME}/Library/LaunchAgents"
UID_NUM="$(id -u)"

GUARD_LABEL="com.user.capslockguard"
GUARD_PLIST="${LAUNCH_AGENTS_DIR}/${GUARD_LABEL}.plist"
OLD_LABEL="com.user.capslockdelay"
OLD_PLIST="${LAUNCH_AGENTS_DIR}/${OLD_LABEL}.plist"
HOTKEY_BACKUP="${BACKUP_DIR}/com.apple.symbolichotkeys.plist"

echo "[1/5] 停止並移除 LaunchAgent..."
launchctl bootout "gui/${UID_NUM}/${GUARD_LABEL}" 2>/dev/null || true
launchctl bootout "gui/${UID_NUM}/${OLD_LABEL}" 2>/dev/null || true
rm -f "${GUARD_PLIST}"

echo "[2/5] 移除本機編譯二進位檔..."
rm -f "${BIN_DIR}/capslock-guard" "${BIN_DIR}/capslock-f18-switcher"

echo "[3/5] 清除 NSGlobalDomain 設定並重啟 com.apple.hiservices-xpcservice..."
defaults delete NSGlobalDomain AppleCapsLockDelayOverrideDurationForLanguageSwitch 2>/dev/null || true
defaults write NSGlobalDomain TISRomanSwitchState -int 1
OLD_HIS_PID="$(pgrep -x com.apple.hiservices-xpcservice 2>/dev/null || true)"
if [[ -n "${OLD_HIS_PID}" ]]; then
    if pkill -9 -x com.apple.hiservices-xpcservice 2>/dev/null; then
        echo "  已強制重啟 com.apple.hiservices-xpcservice (舊 PID: ${OLD_HIS_PID})，macOS 會在下次呼叫時自動重建並載入新設定。"
    else
        echo "  ⚠️ 無法結束 com.apple.hiservices-xpcservice (PID: ${OLD_HIS_PID})，請重新登入或重開機使設定生效。"
    fi
fi

echo "[4/5] 重設鍵盤 UserKeyMapping..."
hidutil property --matching '{"PrimaryUsagePage":1,"PrimaryUsage":6}' --set '{"UserKeyMapping":[]}' >/dev/null

echo "[5/5] 還原系統快捷鍵備份（若存在）..."
if [[ -f "${HOTKEY_BACKUP}" ]]; then
    defaults import com.apple.symbolichotkeys "${HOTKEY_BACKUP}"
    /System/Library/PrivateFrameworks/SystemAdministration.framework/Resources/activateSettings -u
    echo "  已從備份還原 com.apple.symbolichotkeys"
else
    echo "  未找到 symbolichotkeys 備份，略過還原。"
fi

echo
echo "✅ 已完整解除安裝與還原設定。"
echo "   （提示：系統預設的 75ms CapsLockDelayOverride 會在重開機或重新連線鍵盤時恢復，若要立即恢復預設可執行：hidutil property --matching '{\"PrimaryUsagePage\":1,\"PrimaryUsage\":6}' --set '{\"CapsLockDelay\":75,\"CapsLockDelayOverride\":-1}'）"
