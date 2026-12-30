# macos-capslock-zero-delay

[繁體中文](#繁體中文) | [English](#english)

## 繁體中文

解決 macOS 開啟「使用大寫鎖定鍵切換 ABC」時，按 Caps Lock 切換輸入法延遲與吞鍵的問題。

實測環境：macOS 27.2.1 (26B131) arm64，內建鍵盤 + Kzzi-K75 5.0 (BLE)。

### 原因

常見做法是設 `hidutil property --set '{"CapsLockDelayOverride":0}'` 再掛一個每 10 秒跑一次的 LaunchAgent，但仍會延遲，原因有三層：

1. **`com.apple.hiservices-xpcservice` 會把值覆寫回 `-1`**
   - `TISRomanSwitchState = 1` 時，HIToolbox 會呼叫 `-[XPCRequestHandler _setCapsLockDelayOverride:]`。
   - 該函式讀 `NSGlobalDomain` 的 `AppleCapsLockDelayOverrideDurationForLanguageSwitch`，未設定時預設 `-1` 並快取在行程內，隨時把 `CapsLockDelayOverride` 寫回 `-1`（啟用 ~75ms 防誤觸延遲）。
   - 解法：寫入 `AppleCapsLockDelayOverrideDurationForLanguageSwitch = 0` 並重啟 `com.apple.hiservices-xpcservice`，搭配事件驅動守護程式在鍵盤重連/喚醒時補寫 `CapsLockDelay=0`、`CapsLockDelayOverride=0`（只針對 `PrimaryUsagePage=1, PrimaryUsage=6`）。

2. **BLE 鍵盤同步寫入 LED 造成阻塞**
   - `TISRomanSwitchState = 1` 下，每次短按 Caps Lock 都會觸發 `IOHIDKeyboardFilter::updateCapslockLED`，對 BLE 鍵盤送 3 次同步 GATT write（即使 LED 本來就是 Off），常態延遲 30–60ms；實測遇到 BLE 重傳時會卡死鍵盤佇列達 649ms。
   - `processKeyMappings` 執行順序早於 `processCapsLockDelay` / LED 更新，把 Caps Lock 硬體鍵碼重映射成 F18（Tier 2）可直接繞過。

3. **macOS 原生行為**
   - `TISRomanSwitchState = 1` 下，短按切輸入法、長按 ~0.4–0.5s 才是 Caps Lock，並附帶游標旁 `CursorUIViewService` 氣泡。

完整反組譯與 `log show` 時間軸見 `docs/forensic-analysis.md`。

### 方案比較

| Tier | 腳本 | 權限 | BLE 鍵盤延遲 | 內建鍵盤 | Caps Lock 大寫鎖定 |
| :--- | :--- | :--- | :--- | :--- | :--- |
| Tier 1 | `scripts/install-tier1-native.sh` | 無 | 消除 75ms；仍受 BLE LED 寫入影響 (~30–60ms) | 無系統延遲 | 原生（長按 ~0.4–0.5s） |
| Tier 2A | `scripts/install-tier2-f18.sh` | 無 | `< 5ms`（繞過 LED 寫入） | `< 5ms` | 改用其他鍵或搭配 Tier 2B |
| Tier 2B | `src/capslock-f18-switcher.swift` | Accessibility | `< 5ms`（可 `--on-keydown` 按下即切） | `< 5ms` | 長按 `>= 350ms` 或 `Shift+CapsLock` |

- 藍牙機械鍵盤建議用 Tier 2A / 2B，或改走 2.4GHz / 有線連線。
- Tier 1 安裝的是事件驅動 Swift 常駐程式 `com.user.capslockguard`（`~/.local/bin/capslock-guard`），平常 0% CPU，只在開機、喚醒、使用者切換、鍵盤熱插拔（`IOServiceAddMatchingNotification`）時執行。

### 使用方式

```bash
git clone https://github.com/h20050907/macos-capslock-zero-delay.git
cd macos-capslock-zero-delay

# Tier 1：原生行為，零權限
bash scripts/install-tier1-native.sh

# Tier 2A：F18 硬體重映射（BLE 鍵盤推薦），零權限
bash scripts/install-tier2-f18.sh

# Tier 2B（選配）：在 Tier 2A 上加回長按大寫鎖定
swiftc -O -swift-version 5 -framework Cocoa -framework Carbon -framework IOKit \
  src/capslock-f18-switcher.swift -o ~/.local/bin/capslock-f18-switcher
~/.local/bin/capslock-f18-switcher --prompt

# 診斷 / 實測延遲 / 移除還原
bash scripts/diagnose.sh
bash scripts/measure-latency.sh
bash scripts/uninstall.sh
```

- 有裝 Xcode CLT 會從 `src/` 即時編譯（支援 arm64 / Intel）；未裝 CLT 的 Apple Silicon Mac 會直接使用 `dist/` 預編譯檔（macOS 12+）。
- 不想 clone 可直接把 `scripts/standalone-paste-tier1.sh` 貼進終端機執行。
- Tier 2A / Tier 1 可隨時互切，備份依 `<LocalHostName>` 分開放 `backup/`（已加入 `.gitignore`）。

### 檔案結構

- `src/capslock-guard.swift` — 事件驅動 IOKit / Workspace HID 屬性守護程式
- `src/capslock-f18-switcher.swift` — F18 `CGEventTap` + `TISSelectInputSource` 切換器
- `dist/` — 預編譯 arm64 binary（macOS 12.0+）
- `scripts/build-dist.sh` — 重建 `dist/`
- `scripts/install-tier1-native.sh` / `install-tier2-f18.sh` / `uninstall.sh`
- `scripts/standalone-paste-tier1.sh` — 單檔版 Tier 1 安裝腳本
- `scripts/diagnose.sh` / `measure-latency.sh` — 狀態診斷與延遲量測
- `docs/forensic-analysis.md` — 反組譯與日誌取證筆記

---

## English

Eliminates Caps Lock input-source switching delay and dropped keystrokes on macOS when "Use the Caps Lock key to switch to and from ABC" is enabled.

Tested on macOS 27.2.1 (26B131) arm64 with built-in keyboard + Kzzi-K75 5.0 (BLE).

### Root Causes

The common workaround (`hidutil property --set '{"CapsLockDelayOverride":0}'` + a 10-second polling LaunchAgent) still suffers from latency due to three layers:

1. **`com.apple.hiservices-xpcservice` overwrites the value back to `-1`**
   - When `TISRomanSwitchState = 1`, HIToolbox invokes `-[XPCRequestHandler _setCapsLockDelayOverride:]`.
   - It reads `AppleCapsLockDelayOverrideDurationForLanguageSwitch` from `NSGlobalDomain`, defaults to `-1` when unset (and caches it in-process), repeatedly resetting `CapsLockDelayOverride` back to `-1` (~75ms debounce delay).
   - Fix: set `AppleCapsLockDelayOverrideDurationForLanguageSwitch = 0`, restart `com.apple.hiservices-xpcservice`, and run an event-driven daemon that reapplies `CapsLockDelay=0` and `CapsLockDelayOverride=0` on keyboard reconnect/wake (scoped to `PrimaryUsagePage=1, PrimaryUsage=6`).

2. **Synchronous BLE LED writes block the keyboard queue**
   - Under `TISRomanSwitchState = 1`, every short press triggers `IOHIDKeyboardFilter::updateCapslockLED`, issuing 3 synchronous GATT writes to BLE keyboards (even when the LED is already Off), causing 30–60ms typical latency and up to 649ms stalls on BLE retransmissions.
   - `processKeyMappings` runs before `processCapsLockDelay` / LED updates, so hardware-remapping Caps Lock to F18 (Tier 2) bypasses it completely.

3. **Native macOS behavior**
   - Under `TISRomanSwitchState = 1`, short press switches input source, long press (~0.4–0.5s) toggles Caps Lock, accompanied by the `CursorUIViewService` bubble next to the cursor.

See `docs/forensic-analysis.md` for full disassembly and `log show` timelines.

### Tier Comparison

| Tier | Script | Permissions | BLE Keyboard Latency | Built-in Keyboard | Caps Lock Toggle |
| :--- | :--- | :--- | :--- | :--- | :--- |
| Tier 1 | `scripts/install-tier1-native.sh` | None | Removes 75ms; still subject to BLE LED writes (~30–60ms) | No OS delay | Native (long press ~0.4–0.5s) |
| Tier 2A | `scripts/install-tier2-f18.sh` | None | `< 5ms` (bypasses LED writes) | `< 5ms` | Remap another key or pair with Tier 2B |
| Tier 2B | `src/capslock-f18-switcher.swift` | Accessibility | `< 5ms` (supports `--on-keydown`) | `< 5ms` | Long press `>= 350ms` or `Shift+CapsLock` |

- For Bluetooth mechanical keyboards, Tier 2A / 2B (or 2.4GHz / wired mode) is recommended.
- Tier 1 installs an event-driven Swift daemon `com.user.capslockguard` (`~/.local/bin/capslock-guard`) that uses 0% CPU at idle and only triggers on boot, wake, user switch, or keyboard hotplug (`IOServiceAddMatchingNotification`).

### Usage

```bash
git clone https://github.com/h20050907/macos-capslock-zero-delay.git
cd macos-capslock-zero-delay

# Tier 1: native behavior, zero permissions
bash scripts/install-tier1-native.sh

# Tier 2A: F18 hardware remap (recommended for BLE keyboards), zero permissions
bash scripts/install-tier2-f18.sh

# Tier 2B (optional): restore long-press Caps Lock on top of Tier 2A
swiftc -O -swift-version 5 -framework Cocoa -framework Carbon -framework IOKit \
  src/capslock-f18-switcher.swift -o ~/.local/bin/capslock-f18-switcher
~/.local/bin/capslock-f18-switcher --prompt

# Diagnose / measure latency / uninstall & restore
bash scripts/diagnose.sh
bash scripts/measure-latency.sh
bash scripts/uninstall.sh
```

- Compiles from `src/` when Xcode CLT is installed (supports arm64 / Intel); Apple Silicon Macs without CLT use prebuilt binaries in `dist/` (macOS 12+).
- To install Tier 1 without cloning, paste `scripts/standalone-paste-tier1.sh` directly into Terminal.
- You can freely switch between Tier 2A and Tier 1; backups are separated by `<LocalHostName>` under `backup/` (gitignored).

### File Structure

- `src/capslock-guard.swift` — Event-driven IOKit / Workspace HID property daemon
- `src/capslock-f18-switcher.swift` — F18 `CGEventTap` + `TISSelectInputSource` switcher
- `dist/` — Prebuilt arm64 binaries (macOS 12.0+)
- `scripts/build-dist.sh` — Rebuild `dist/`
- `scripts/install-tier1-native.sh` / `install-tier2-f18.sh` / `uninstall.sh`
- `scripts/standalone-paste-tier1.sh` — Single-file Tier 1 installer
- `scripts/diagnose.sh` / `measure-latency.sh` — Diagnostics and latency benchmark
- `docs/forensic-analysis.md` — Disassembly and log forensics notes
